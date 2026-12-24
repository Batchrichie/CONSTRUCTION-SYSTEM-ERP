-- Phase 9.6: accounts payable subledger-to-general-ledger reconciliation.
-- Read-only historical report; this function never creates or changes journals.

CREATE OR REPLACE FUNCTION public.supplier_payables_gl_reconciliation(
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
  v_bill_total numeric(20,4);
  v_payment_total numeric(20,4);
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
     OR NOT private.has_company_permission(p_company_id, 'supplier_bills.read')
     OR NOT private.has_company_permission(p_company_id, 'supplier_payments.read') THEN
    RAISE EXCEPTION 'You do not have permission to view complete payables reconciliation for this company'
      USING errcode = '42501';
  END IF;

  SELECT c.base_currency
  INTO v_currency
  FROM public.companies c
  WHERE c.id = p_company_id;

  IF v_currency IS NULL THEN
    RAISE EXCEPTION 'Company not found' USING errcode = 'P0002';
  END IF;

  -- Supplier posting currently supports the company's base currency only.
  -- Keep the historical control account readable if later deactivated.
  SELECT a.*
  INTO v_control_account
  FROM public.chart_of_accounts a
  WHERE a.company_id = p_company_id
    AND a.account_code = '2110'
    AND a.account_type = 'liability'
    AND a.account_subtype = 'trade_payables';

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Trade Payables control account (2110) is not configured'
      USING errcode = 'P0002';
  END IF;

  -- Bills increase payables. Use the linked source journal date so the report
  -- respects the accounting posting date rather than the draft document date.
  SELECT coalesce(sum(t.total_amount), 0)::numeric(20,4)
  INTO v_bill_total
  FROM public.supplier_bill_totals t
  JOIN public.supplier_bills b
    ON b.company_id = t.company_id AND b.id = t.bill_id
  JOIN public.journal_entries j
    ON j.company_id = b.company_id AND j.id = b.posted_journal_entry_id
  WHERE b.company_id = p_company_id
    AND b.status = 'posted'
    AND j.journal_date <= p_as_of_date
    AND j.status IN ('posted', 'reversed');

  -- Posted supplier payments reduce payables when posted. Allocation is only
  -- a subledger settlement detail and must not be counted as another payment.
  SELECT coalesce(sum(p.amount), 0)::numeric(20,4)
  INTO v_payment_total
  FROM public.supplier_payments p
  JOIN public.journal_entries j
    ON j.company_id = p.company_id AND j.id = p.posted_journal_entry_id
  WHERE p.company_id = p_company_id
    AND p.status = 'posted'
    AND j.journal_date <= p_as_of_date
    AND j.status IN ('posted', 'reversed');

  v_subledger_balance := (v_bill_total - v_payment_total)::numeric(20,4);

  -- Trade Payables is a credit-normal liability account.
  -- Include both posted source journals and their posted reversals in the GL.
  SELECT coalesce(sum(jl.credit - jl.debit), 0)::numeric(20,4)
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

REVOKE ALL ON FUNCTION public.supplier_payables_gl_reconciliation(uuid, date)
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.supplier_payables_gl_reconciliation(uuid, date)
  TO authenticated;

COMMENT ON FUNCTION public.supplier_payables_gl_reconciliation(uuid, date) IS
  'Compares posted supplier bill and payment balances with Trade Payables account 2110 as at a supplied date. Uses linked journal dates, treats payments as settlement once (allocations are not double-counted), and is read-only and permission checked.';
