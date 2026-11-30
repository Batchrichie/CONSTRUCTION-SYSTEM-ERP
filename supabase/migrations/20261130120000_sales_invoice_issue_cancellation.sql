-- Phase 8.4: controlled customer invoice issue and cancellation.
-- Invoice issue records a receivable against the contract-liability control account.
-- It deliberately does not recognise construction revenue. Tax-bearing invoices are
-- blocked until effective-dated tax configuration and account mapping are delivered.

ALTER TABLE public.sales_invoices
  ADD COLUMN issued_journal_entry_id uuid,
  ADD COLUMN cancellation_journal_entry_id uuid,
  ADD COLUMN cancellation_reason text;

ALTER TABLE public.sales_invoices
  ADD CONSTRAINT sales_invoices_issued_journal_fk
    FOREIGN KEY (company_id, issued_journal_entry_id)
    REFERENCES public.journal_entries(company_id, id) ON DELETE RESTRICT,
  ADD CONSTRAINT sales_invoices_cancellation_journal_fk
    FOREIGN KEY (company_id, cancellation_journal_entry_id)
    REFERENCES public.journal_entries(company_id, id) ON DELETE RESTRICT;

CREATE UNIQUE INDEX sales_invoices_issued_journal_unique
  ON public.sales_invoices(company_id, issued_journal_entry_id)
  WHERE issued_journal_entry_id IS NOT NULL;
CREATE UNIQUE INDEX sales_invoices_cancellation_journal_unique
  ON public.sales_invoices(company_id, cancellation_journal_entry_id)
  WHERE cancellation_journal_entry_id IS NOT NULL;

INSERT INTO public.permissions(code,module,description) VALUES
  ('sales_invoices.issue','sales_invoices','Issue customer invoices and create receivable postings'),
  ('sales_invoices.cancel','sales_invoices','Cancel customer invoices using controlled reversals')
ON CONFLICT (code) DO NOTHING;

INSERT INTO public.role_permissions(role_id,permission_id)
SELECT r.id,p.id
FROM public.roles r
JOIN public.permissions p ON p.code IN ('sales_invoices.issue','sales_invoices.cancel')
WHERE r.code='accountant'
ON CONFLICT DO NOTHING;

CREATE OR REPLACE FUNCTION private.record_sales_invoice_status_update()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_note text;
BEGIN
  IF new.status IS NOT DISTINCT FROM old.status THEN
    RETURN new;
  END IF;

  v_note := CASE new.status
    WHEN 'issued' THEN 'Invoice issued and receivable journal posted'
    WHEN 'cancelled' THEN coalesce(nullif(btrim(new.cancellation_reason),''),'Invoice cancelled')
    ELSE NULL
  END;

  INSERT INTO public.sales_invoice_status_history(
    company_id,invoice_id,from_status,to_status,note,changed_by
  ) VALUES (
    new.company_id,new.id,old.status,new.status,v_note,auth.uid()
  );
  RETURN new;
END;
$$;

REVOKE ALL ON FUNCTION private.record_sales_invoice_status_update()
  FROM public,anon,authenticated;

CREATE TRIGGER sales_invoices_record_status_transition
AFTER UPDATE OF status ON public.sales_invoices
FOR EACH ROW
WHEN (old.status IS DISTINCT FROM new.status)
EXECUTE FUNCTION private.record_sales_invoice_status_update();

-- Generic journal reversal must not bypass the invoice cancellation lifecycle.
-- This transaction-scoped private context is written only by the invoice-cancel RPC.
CREATE TABLE private.sales_invoice_reversal_context (
  transaction_id bigint NOT NULL,
  company_id uuid NOT NULL,
  invoice_id uuid NOT NULL,
  actor_user_id uuid NOT NULL,
  PRIMARY KEY(transaction_id,company_id,invoice_id)
);
REVOKE ALL ON private.sales_invoice_reversal_context FROM public,anon,authenticated;

CREATE OR REPLACE FUNCTION private.guard_sales_invoice_journal_reversal()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_source_module text;
  v_source_type text;
  v_source_id uuid;
BEGIN
  IF new.reversal_of_journal_id IS NULL THEN
    RETURN new;
  END IF;

  SELECT j.source_module,j.source_type,j.source_id
  INTO v_source_module,v_source_type,v_source_id
  FROM public.journal_entries j
  WHERE j.company_id=new.company_id AND j.id=new.reversal_of_journal_id;

  IF v_source_module='sales_invoices' AND v_source_type='invoice_issue'
     AND NOT EXISTS (
       SELECT 1 FROM private.sales_invoice_reversal_context c
       WHERE c.transaction_id=txid_current()
         AND c.company_id=new.company_id
         AND c.invoice_id=v_source_id
         AND c.actor_user_id=auth.uid()
     ) THEN
    RAISE EXCEPTION 'Sales invoice journals can only be reversed through invoice cancellation';
  END IF;
  RETURN new;
END;
$$;;

REVOKE ALL ON FUNCTION private.guard_sales_invoice_journal_reversal()
  FROM public,anon,authenticated;

CREATE TRIGGER journal_entries_guard_sales_invoice_reversal
BEFORE INSERT ON public.journal_entries
FOR EACH ROW EXECUTE FUNCTION private.guard_sales_invoice_journal_reversal();

CREATE OR REPLACE FUNCTION private.issue_sales_invoice(
  p_company_id uuid,
  p_invoice_id uuid
)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_invoice public.sales_invoices%ROWTYPE;
  v_company_currency char(3);
  v_subtotal numeric(20,4);
  v_total numeric(20,4);
  v_line_count integer;
  v_period_id uuid;
  v_receivable_account_id uuid;
  v_contract_liability_account_id uuid;
  v_journal_id uuid;
  v_journal_number text;
  v_existing_hash text;
  v_request_hash text;
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Authentication is required' USING errcode='28000';
  END IF;
  IF NOT private.has_company_permission(p_company_id,'sales_invoices.issue')
     OR NOT private.has_company_permission(p_company_id,'accounting.post') THEN
    RAISE EXCEPTION 'You do not have permission to issue invoices for this company'
      USING errcode='42501';
  END IF;

  SELECT * INTO v_invoice
  FROM public.sales_invoices i
  WHERE i.company_id=p_company_id AND i.id=p_invoice_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Customer invoice not found for this company' USING errcode='P0002';
  END IF;

  IF v_invoice.status='issued' THEN
    SELECT j.journal_number INTO v_journal_number
    FROM public.journal_entries j
    WHERE j.company_id=p_company_id AND j.id=v_invoice.issued_journal_entry_id
      AND j.status IN ('posted','reversed');
    IF v_journal_number IS NULL THEN
      RAISE EXCEPTION 'Issued invoice is missing its linked journal entry';
    END IF;
    RETURN v_journal_number;
  END IF;
  IF v_invoice.status<>'draft' THEN
    RAISE EXCEPTION 'Only draft invoices can be issued' USING errcode='22023';
  END IF;

  SELECT c.base_currency INTO v_company_currency
  FROM public.companies c WHERE c.id=p_company_id;
  IF v_invoice.currency_code<>v_company_currency THEN
    RAISE EXCEPTION 'Invoice currency must match the company base currency until foreign-currency receivables are supported'
      USING errcode='22023';
  END IF;

  IF v_invoice.tax_amount<>0 THEN
    RAISE EXCEPTION 'Tax-bearing invoices cannot be issued until effective-dated tax configuration and tax account mapping are available'
      USING errcode='22023';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.business_parties p
    WHERE p.company_id=p_company_id AND p.id=v_invoice.customer_party_id
      AND p.is_customer AND p.status='active'
  ) THEN
    RAISE EXCEPTION 'Invoice customer must remain active in this company' USING errcode='23514';
  END IF;

  IF v_invoice.project_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.projects p
    WHERE p.company_id=p_company_id AND p.id=v_invoice.project_id
      AND (p.customer_party_id IS NULL OR p.customer_party_id=v_invoice.customer_party_id)
  ) THEN
    RAISE EXCEPTION 'Invoice project must belong to this company and customer' USING errcode='23514';
  END IF;

  IF v_invoice.project_contract_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.project_contracts c
    WHERE c.company_id=p_company_id AND c.id=v_invoice.project_contract_id
      AND c.project_id=v_invoice.project_id
      AND (c.customer_party_id IS NULL OR c.customer_party_id=v_invoice.customer_party_id)
  ) THEN
    RAISE EXCEPTION 'Invoice contract must belong to the selected project and customer' USING errcode='23514';
  END IF;

  SELECT count(*)::integer,coalesce(sum(li.line_total),0)::numeric(20,4)
  INTO v_line_count,v_subtotal
  FROM public.sales_invoice_items li
  WHERE li.company_id=p_company_id AND li.invoice_id=p_invoice_id;

  IF v_line_count=0 OR v_subtotal<=0 THEN
    RAISE EXCEPTION 'Invoice must contain at least one priced line' USING errcode='23514';
  END IF;
  IF v_invoice.discount_amount>v_subtotal THEN
    RAISE EXCEPTION 'Invoice discount cannot exceed its line subtotal' USING errcode='23514';
  END IF;

  v_total := (v_subtotal-v_invoice.discount_amount+v_invoice.tax_amount)::numeric(20,4);
  IF v_total<=0 THEN
    RAISE EXCEPTION 'Invoice total must be greater than zero' USING errcode='23514';
  END IF;

  SELECT p.id INTO v_period_id
  FROM public.accounting_periods p
  JOIN public.fiscal_years fy
    ON fy.company_id=p.company_id AND fy.id=p.fiscal_year_id
  WHERE p.company_id=p_company_id
    AND v_invoice.invoice_date BETWEEN p.start_date AND p.end_date
    AND p.status='open' AND fy.status='open'
  LIMIT 1;
  IF v_period_id IS NULL THEN
    RAISE EXCEPTION 'No open accounting period covers the invoice date';
  END IF;

  SELECT a.id INTO v_receivable_account_id
  FROM public.chart_of_accounts a
  WHERE a.company_id=p_company_id AND a.account_code='1140'
    AND a.account_type='asset' AND a.account_subtype='trade_receivables'
    AND a.is_active AND a.is_postable;
  IF v_receivable_account_id IS NULL THEN
    RAISE EXCEPTION 'Active Trade Receivables control account (1140) is not configured';
  END IF;

  SELECT a.id INTO v_contract_liability_account_id
  FROM public.chart_of_accounts a
  WHERE a.company_id=p_company_id AND a.account_code='2160'
    AND a.account_type='liability' AND a.account_subtype='contract_liabilities'
    AND a.is_active AND a.is_postable;
  IF v_contract_liability_account_id IS NULL THEN
    RAISE EXCEPTION 'Active Contract Liabilities control account (2160) is not configured';
  END IF;

  v_request_hash := md5(jsonb_build_object(
    'invoice_id',p_invoice_id,'invoice_number',v_invoice.invoice_number,
    'invoice_date',v_invoice.invoice_date,'currency',v_invoice.currency_code,
    'subtotal',v_subtotal,'discount',v_invoice.discount_amount,
    'tax',v_invoice.tax_amount,'total',v_total,
    'receivable_account',v_receivable_account_id,
    'contract_liability_account',v_contract_liability_account_id
  )::text);

  SELECT j.id,j.request_hash,j.journal_number
  INTO v_journal_id,v_existing_hash,v_journal_number
  FROM public.journal_entries j
  WHERE j.company_id=p_company_id
    AND j.idempotency_key='sales-invoice-issue:'||p_invoice_id::text;

  IF v_journal_id IS NOT NULL THEN
    IF v_existing_hash IS DISTINCT FROM v_request_hash THEN
      RAISE EXCEPTION 'Invoice issue idempotency key conflicts with a different journal payload'
        USING errcode='23505';
    END IF;
    IF v_journal_number IS NULL THEN
      v_journal_number := private.post_journal_entry(v_journal_id);
    END IF;
  ELSE
    INSERT INTO public.journal_entries(
      company_id,fiscal_period_id,journal_date,description,reference,
      source_module,source_type,source_id,currency_code,exchange_rate,
      total_debit,total_credit,status,idempotency_key,request_hash,created_by
    ) VALUES (
      p_company_id,v_period_id,v_invoice.invoice_date,
      'Customer invoice '||v_invoice.invoice_number,
      v_invoice.invoice_number,'sales_invoices','invoice_issue',p_invoice_id,
      v_invoice.currency_code,1,v_total,v_total,'draft',
      'sales-invoice-issue:'||p_invoice_id::text,v_request_hash,v_user_id
    ) RETURNING id INTO v_journal_id;

    INSERT INTO public.journal_lines(
      company_id,journal_entry_id,account_id,line_number,description,debit,credit
    ) VALUES
      (p_company_id,v_journal_id,v_receivable_account_id,1,
       'Customer receivable - '||v_invoice.invoice_number,v_total,0),
      (p_company_id,v_journal_id,v_contract_liability_account_id,2,
       'Unrecognised billed consideration - '||v_invoice.invoice_number,0,v_total);

    v_journal_number := private.post_journal_entry(v_journal_id);
  END IF;

  UPDATE public.sales_invoices
  SET status='issued',issued_journal_entry_id=v_journal_id,updated_at=now()
  WHERE company_id=p_company_id AND id=p_invoice_id AND status='draft';

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Invoice status changed while it was being issued';
  END IF;

  INSERT INTO public.audit_logs(
    company_id,actor_user_id,action,entity_table,entity_id,old_values,new_values
  ) VALUES (
    p_company_id,v_user_id,'sales_invoice.issued','sales_invoices',p_invoice_id::text,
    jsonb_build_object('status','draft'),
    jsonb_build_object('status','issued','journal_entry_id',v_journal_id,
      'journal_number',v_journal_number,'total',v_total,'currency',v_invoice.currency_code)
  );

  RETURN v_journal_number;
END;
$$;

CREATE OR REPLACE FUNCTION private.cancel_sales_invoice(
  p_company_id uuid,
  p_invoice_id uuid,
  p_cancellation_date date,
  p_reason text
)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_invoice public.sales_invoices%ROWTYPE;
  v_reversal_number text;
  v_reversal_id uuid;
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Authentication is required' USING errcode='28000';
  END IF;
  IF NOT private.has_company_permission(p_company_id,'sales_invoices.cancel')
     OR NOT private.has_company_permission(p_company_id,'accounting.post') THEN
    RAISE EXCEPTION 'You do not have permission to cancel invoices for this company'
      USING errcode='42501';
  END IF;
  IF p_cancellation_date IS NULL OR p_reason IS NULL OR length(btrim(p_reason))<3 OR length(btrim(p_reason))>500 THEN
    RAISE EXCEPTION 'A cancellation date and reason of at least three characters are required'
      USING errcode='22023';
  END IF;

  SELECT * INTO v_invoice
  FROM public.sales_invoices i
  WHERE i.company_id=p_company_id AND i.id=p_invoice_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Customer invoice not found for this company' USING errcode='P0002';
  END IF;

  IF v_invoice.status='cancelled' THEN
    IF v_invoice.cancellation_journal_entry_id IS NOT NULL THEN
      SELECT j.journal_number INTO v_reversal_number
      FROM public.journal_entries j
      WHERE j.company_id=p_company_id AND j.id=v_invoice.cancellation_journal_entry_id;
    END IF;
    RETURN v_reversal_number;
  END IF;
  IF v_invoice.status NOT IN ('draft','issued') THEN
    RAISE EXCEPTION 'Only draft or issued invoices can be cancelled' USING errcode='22023';
  END IF;

  IF v_invoice.status='issued' THEN
    IF v_invoice.issued_journal_entry_id IS NULL THEN
      RAISE EXCEPTION 'Issued invoice is missing its original posted journal';
    END IF;
    INSERT INTO private.sales_invoice_reversal_context(
      transaction_id,company_id,invoice_id,actor_user_id
    ) VALUES(txid_current(),p_company_id,p_invoice_id,v_user_id)
    ON CONFLICT(transaction_id,company_id,invoice_id) DO NOTHING;

    v_reversal_number := private.reverse_journal_entry(
      v_invoice.issued_journal_entry_id,p_cancellation_date,btrim(p_reason)
    );

    DELETE FROM private.sales_invoice_reversal_context
    WHERE transaction_id=txid_current() AND company_id=p_company_id
      AND invoice_id=p_invoice_id AND actor_user_id=v_user_id;

    SELECT j.id INTO v_reversal_id
    FROM public.journal_entries j
    WHERE j.company_id=p_company_id
      AND j.reversal_of_journal_id=v_invoice.issued_journal_entry_id;
    IF v_reversal_id IS NULL THEN
      RAISE EXCEPTION 'Invoice reversal journal was not created';
    END IF;
  END IF;

  UPDATE public.sales_invoices
  SET status='cancelled',
      cancellation_reason=btrim(p_reason),
      cancellation_journal_entry_id=v_reversal_id,
      updated_at=now()
  WHERE company_id=p_company_id AND id=p_invoice_id
    AND status IN ('draft','issued');

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Invoice status changed while it was being cancelled';
  END IF;

  INSERT INTO public.audit_logs(
    company_id,actor_user_id,action,entity_table,entity_id,old_values,new_values
  ) VALUES (
    p_company_id,v_user_id,'sales_invoice.cancelled','sales_invoices',p_invoice_id::text,
    jsonb_build_object('status',v_invoice.status,'issued_journal_entry_id',v_invoice.issued_journal_entry_id),
    jsonb_build_object('status','cancelled','reason',btrim(p_reason),
      'cancellation_date',p_cancellation_date,'reversal_journal_id',v_reversal_id,
      'reversal_journal_number',v_reversal_number)
  );

  RETURN v_reversal_number;
END;
$$;

REVOKE ALL ON FUNCTION private.issue_sales_invoice(uuid,uuid) FROM public,anon;
REVOKE ALL ON FUNCTION private.cancel_sales_invoice(uuid,uuid,date,text) FROM public,anon;
GRANT EXECUTE ON FUNCTION private.issue_sales_invoice(uuid,uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION private.cancel_sales_invoice(uuid,uuid,date,text) TO authenticated;

CREATE OR REPLACE FUNCTION public.issue_sales_invoice(
  p_company_id uuid,
  p_invoice_id uuid
)
RETURNS text
LANGUAGE sql
SECURITY INVOKER
SET search_path = ''
AS $$
  SELECT private.issue_sales_invoice(p_company_id,p_invoice_id);
$$;

CREATE OR REPLACE FUNCTION public.cancel_sales_invoice(
  p_company_id uuid,
  p_invoice_id uuid,
  p_cancellation_date date DEFAULT current_date,
  p_reason text DEFAULT NULL
)
RETURNS text
LANGUAGE sql
SECURITY INVOKER
SET search_path = ''
AS $$
  SELECT private.cancel_sales_invoice(
    p_company_id,p_invoice_id,p_cancellation_date,p_reason
  );
$$;

REVOKE ALL ON FUNCTION public.issue_sales_invoice(uuid,uuid) FROM public,anon;
REVOKE ALL ON FUNCTION public.cancel_sales_invoice(uuid,uuid,date,text) FROM public,anon;
GRANT EXECUTE ON FUNCTION public.issue_sales_invoice(uuid,uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cancel_sales_invoice(uuid,uuid,date,text) TO authenticated;

COMMENT ON FUNCTION public.issue_sales_invoice(uuid,uuid) IS
  'Issues a draft invoice under company permissions, posting debit trade receivables and credit contract liabilities. Does not recognise revenue; tax and foreign currency are blocked until configured.';
COMMENT ON FUNCTION public.cancel_sales_invoice(uuid,uuid,date,text) IS
  'Cancels a draft or issued invoice. Issued invoices are cancelled only through the existing posted-journal reversal engine; original invoice and journal history remain immutable.';
