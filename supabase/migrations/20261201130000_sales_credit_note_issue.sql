-- Phase 8.6 Step 2: controlled credit-note issue and receivable adjustment.
-- Credit notes reduce the billed receivable and the related contract liability.
-- They do not recognise revenue and never rewrite the original invoice.

ALTER TABLE public.sales_credit_notes
  ADD COLUMN issued_journal_entry_id uuid;

ALTER TABLE public.sales_credit_notes
  ADD CONSTRAINT sales_credit_notes_issued_journal_fk
    FOREIGN KEY(company_id,issued_journal_entry_id)
    REFERENCES public.journal_entries(company_id,id) ON DELETE RESTRICT;

CREATE UNIQUE INDEX sales_credit_notes_issued_journal_unique
  ON public.sales_credit_notes(company_id,issued_journal_entry_id)
  WHERE issued_journal_entry_id IS NOT NULL;

CREATE INDEX sales_credit_notes_invoice_status_idx
  ON public.sales_credit_notes(company_id,invoice_id,status);

INSERT INTO public.permissions(code,module,description) VALUES
  ('sales_credit_notes.issue','sales_credit_notes','Issue customer credit notes and post receivable adjustments')
ON CONFLICT(code) DO NOTHING;

INSERT INTO public.role_permissions(role_id,permission_id)
SELECT r.id,p.id
FROM public.roles r
JOIN public.permissions p ON p.code='sales_credit_notes.issue'
WHERE r.code='accountant'
ON CONFLICT DO NOTHING;

-- Only the issue RPC may transition a draft credit note to issued.
CREATE TABLE private.sales_credit_note_lifecycle_context (
  transaction_id bigint NOT NULL,
  company_id uuid NOT NULL,
  credit_note_id uuid NOT NULL,
  actor_user_id uuid NOT NULL,
  target_status text NOT NULL CHECK(target_status='issued'),
  PRIMARY KEY(transaction_id,company_id,credit_note_id)
);
REVOKE ALL ON private.sales_credit_note_lifecycle_context FROM public,anon,authenticated;

CREATE OR REPLACE FUNCTION private.guard_sales_credit_note_write()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF TG_OP='DELETE' THEN
    RAISE EXCEPTION 'Customer credit notes cannot be deleted; retain the audit history'
      USING errcode='23514';
  END IF;

  IF OLD.status<>'draft' THEN
    RAISE EXCEPTION 'Only draft customer credit notes can be changed'
      USING errcode='23514';
  END IF;

  IF NEW.status IS DISTINCT FROM OLD.status THEN
    IF NEW.status<>'issued'
       OR NEW.issued_journal_entry_id IS NULL
       OR NOT EXISTS (
         SELECT 1 FROM private.sales_credit_note_lifecycle_context c
         WHERE c.transaction_id=txid_current()
           AND c.company_id=NEW.company_id
           AND c.credit_note_id=NEW.id
           AND c.actor_user_id=auth.uid()
           AND c.target_status=NEW.status
       ) THEN
      -- Let authenticated workspace updates reach the table's WITH CHECK
      -- policy so RLS returns the canonical denial. Service-role/internal
      -- calls without an authenticated actor are still rejected here.
      IF auth.uid() IS NULL THEN
        RAISE EXCEPTION 'Credit note status can only change through the controlled issue workflow'
          USING errcode='42501';
      END IF;
      RETURN NEW;
    END IF;
    IF (to_jsonb(NEW)-'status'-'issued_journal_entry_id'-'updated_at')
       IS DISTINCT FROM
       (to_jsonb(OLD)-'status'-'issued_journal_entry_id'-'updated_at') THEN
      RAISE EXCEPTION 'Credit note details cannot be changed during issue'
        USING errcode='23514';
    END IF;
  ELSIF NEW.issued_journal_entry_id IS DISTINCT FROM OLD.issued_journal_entry_id THEN
    RAISE EXCEPTION 'Credit note journal links can only be set during controlled issue'
      USING errcode='42501';
  END IF;

  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION private.guard_sales_credit_note_write() FROM public,anon,authenticated;
CREATE TRIGGER sales_credit_notes_guard_write
BEFORE UPDATE OR DELETE ON public.sales_credit_notes
FOR EACH ROW EXECUTE FUNCTION private.guard_sales_credit_note_write();

-- Do not permit cancellation while any non-cancelled credit note remains
-- linked to the source invoice. Drafts must be resolved first; issued notes
-- must be reversed through their own future controlled cancellation workflow.
CREATE OR REPLACE FUNCTION private.guard_invoice_cancel_after_credit_note()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NEW.status='cancelled' AND OLD.status IS DISTINCT FROM NEW.status
     AND EXISTS (
       SELECT 1 FROM public.sales_credit_notes cn
       WHERE cn.company_id=OLD.company_id
         AND cn.invoice_id=OLD.id
         AND cn.status IN ('draft','issued')
     ) THEN
    RAISE EXCEPTION 'An invoice with an active credit note cannot be cancelled; resolve the credit note first'
      USING errcode='23514';
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION private.guard_invoice_cancel_after_credit_note() FROM public,anon,authenticated;
CREATE TRIGGER sales_invoices_guard_cancel_after_credit_note
BEFORE UPDATE OF status ON public.sales_invoices
FOR EACH ROW EXECUTE FUNCTION private.guard_invoice_cancel_after_credit_note();

-- Credit-note issue journals cannot be reversed through the generic journal
-- reversal RPC. A dedicated cancellation workflow will be added separately.
CREATE OR REPLACE FUNCTION private.guard_sales_credit_note_journal_reversal()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_source_module text;
  v_source_type text;
BEGIN
  IF NEW.reversal_of_journal_id IS NULL THEN
    RETURN NEW;
  END IF;

  SELECT j.source_module,j.source_type
  INTO v_source_module,v_source_type
  FROM public.journal_entries j
  WHERE j.company_id=NEW.company_id AND j.id=NEW.reversal_of_journal_id;

  IF v_source_module='sales_credit_notes' AND v_source_type='credit_note_issue' THEN
    RAISE EXCEPTION 'Credit-note journals can only be reversed through a controlled credit-note cancellation workflow'
      USING errcode='42501';
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION private.guard_sales_credit_note_journal_reversal() FROM public,anon,authenticated;
CREATE TRIGGER journal_entries_guard_sales_credit_note_reversal
BEFORE INSERT ON public.journal_entries
FOR EACH ROW EXECUTE FUNCTION private.guard_sales_credit_note_journal_reversal();

CREATE OR REPLACE FUNCTION private.issue_sales_credit_note(
  p_company_id uuid,
  p_credit_note_id uuid
)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_credit_note public.sales_credit_notes%ROWTYPE;
  v_invoice public.sales_invoices%ROWTYPE;
  v_company_currency char(3);
  v_credit_subtotal numeric(20,4);
  v_credit_total numeric(20,4);
  v_invoice_subtotal numeric(20,4);
  v_invoice_total numeric(20,4);
  v_previously_credited numeric(20,4);
  v_remaining_creditable numeric(20,4);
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
  IF NOT private.has_company_permission(p_company_id,'sales_credit_notes.issue')
     OR NOT private.has_company_permission(p_company_id,'accounting.post') THEN
    RAISE EXCEPTION 'You do not have permission to issue credit notes for this company'
      USING errcode='42501';
  END IF;

  -- Lock the source invoice first so competing credit notes serialize on the
  -- same creditable amount. Then lock the credit-note draft itself.
  SELECT i.* INTO v_invoice
  FROM public.sales_invoices i
  JOIN public.sales_credit_notes cn
    ON cn.company_id=i.company_id AND cn.invoice_id=i.id
  WHERE cn.company_id=p_company_id AND cn.id=p_credit_note_id
  FOR UPDATE OF i;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Customer credit note not found for this company' USING errcode='P0002';
  END IF;

  SELECT * INTO v_credit_note
  FROM public.sales_credit_notes cn
  WHERE cn.company_id=p_company_id AND cn.id=p_credit_note_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Customer credit note not found for this company' USING errcode='P0002';
  END IF;

  IF v_credit_note.status='issued' THEN
    SELECT j.journal_number INTO v_journal_number
    FROM public.journal_entries j
    WHERE j.company_id=p_company_id
      AND j.id=v_credit_note.issued_journal_entry_id
      AND j.status IN ('posted','reversed');
    IF v_journal_number IS NULL THEN
      RAISE EXCEPTION 'Issued credit note is missing its linked journal entry';
    END IF;
    RETURN v_journal_number;
  END IF;
  IF v_credit_note.status<>'draft' THEN
    RAISE EXCEPTION 'Only draft credit notes can be issued' USING errcode='22023';
  END IF;

  IF v_invoice.status<>'issued' OR v_invoice.issued_journal_entry_id IS NULL
     OR NOT EXISTS (
       SELECT 1 FROM public.journal_entries j
       WHERE j.company_id=p_company_id
         AND j.id=v_invoice.issued_journal_entry_id
         AND j.status='posted'
     ) THEN
    RAISE EXCEPTION 'A credit note can only be issued against an invoice with a posted issue journal'
      USING errcode='23514';
  END IF;
  IF v_credit_note.customer_party_id IS DISTINCT FROM v_invoice.customer_party_id
     OR v_credit_note.currency_code IS DISTINCT FROM v_invoice.currency_code THEN
    RAISE EXCEPTION 'Credit note customer and currency must match the original invoice'
      USING errcode='23514';
  END IF;

  SELECT c.base_currency INTO v_company_currency
  FROM public.companies c WHERE c.id=p_company_id;
  IF v_credit_note.currency_code<>v_company_currency THEN
    RAISE EXCEPTION 'Credit note currency must match the company base currency until foreign-currency credit notes are supported'
      USING errcode='22023';
  END IF;
  IF v_credit_note.tax_amount<>0 THEN
    RAISE EXCEPTION 'Tax-bearing credit notes cannot be issued until effective-dated tax configuration and tax account mapping are available'
      USING errcode='22023';
  END IF;

  SELECT count(*)::integer,coalesce(sum(li.line_total),0)::numeric(20,4)
  INTO v_line_count,v_credit_subtotal
  FROM public.sales_credit_note_items li
  WHERE li.company_id=p_company_id AND li.credit_note_id=p_credit_note_id;
  IF v_line_count=0 OR v_credit_subtotal<=0 THEN
    RAISE EXCEPTION 'Credit note must contain at least one priced line'
      USING errcode='23514';
  END IF;
  IF v_credit_note.discount_amount>v_credit_subtotal THEN
    RAISE EXCEPTION 'Credit note discount cannot exceed its line subtotal'
      USING errcode='23514';
  END IF;
  v_credit_total := (v_credit_subtotal-v_credit_note.discount_amount+v_credit_note.tax_amount)::numeric(20,4);
  IF v_credit_total<=0 THEN
    RAISE EXCEPTION 'Credit note total must be greater than zero'
      USING errcode='23514';
  END IF;

  SELECT count(*)::integer,coalesce(sum(li.line_total),0)::numeric(20,4)
  INTO v_line_count,v_invoice_subtotal
  FROM public.sales_invoice_items li
  WHERE li.company_id=p_company_id AND li.invoice_id=v_invoice.id;
  IF v_line_count=0 OR v_invoice_subtotal<=0 OR v_invoice.discount_amount>v_invoice_subtotal THEN
    RAISE EXCEPTION 'Original invoice has invalid lines or totals and cannot support a credit note'
      USING errcode='23514';
  END IF;
  v_invoice_total := (v_invoice_subtotal-v_invoice.discount_amount+v_invoice.tax_amount)::numeric(20,4);
  IF v_invoice_total<=0 THEN
    RAISE EXCEPTION 'Original invoice total must be greater than zero'
      USING errcode='23514';
  END IF;

  SELECT coalesce(sum(t.total_amount),0)::numeric(20,4)
  INTO v_previously_credited
  FROM public.sales_credit_note_totals t
  WHERE t.company_id=p_company_id AND t.invoice_id=v_invoice.id
    AND t.status='issued' AND t.credit_note_id<>p_credit_note_id;
  v_remaining_creditable := v_invoice_total-v_previously_credited;
  IF v_credit_total>v_remaining_creditable THEN
    RAISE EXCEPTION 'Credit note total exceeds the original invoice remaining creditable balance (remaining: %)',
      v_remaining_creditable USING errcode='23514';
  END IF;

  SELECT p.id INTO v_period_id
  FROM public.accounting_periods p
  JOIN public.fiscal_years fy
    ON fy.company_id=p.company_id AND fy.id=p.fiscal_year_id
  WHERE p.company_id=p_company_id
    AND v_credit_note.credit_note_date BETWEEN p.start_date AND p.end_date
    AND p.status='open' AND fy.status='open'
  LIMIT 1;
  IF v_period_id IS NULL THEN
    RAISE EXCEPTION 'No open accounting period covers the credit note date';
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
    'credit_note_id',p_credit_note_id,'credit_note_number',v_credit_note.credit_note_number,
    'credit_note_date',v_credit_note.credit_note_date,'invoice_id',v_invoice.id,
    'currency',v_credit_note.currency_code,'subtotal',v_credit_subtotal,
    'discount',v_credit_note.discount_amount,'tax',v_credit_note.tax_amount,
    'total',v_credit_total,'receivable_account',v_receivable_account_id,
    'contract_liability_account',v_contract_liability_account_id
  )::text);

  SELECT j.id,j.request_hash,j.journal_number
  INTO v_journal_id,v_existing_hash,v_journal_number
  FROM public.journal_entries j
  WHERE j.company_id=p_company_id
    AND j.idempotency_key='sales-credit-note-issue:'||p_credit_note_id::text;
  IF v_journal_id IS NOT NULL THEN
    IF v_existing_hash IS DISTINCT FROM v_request_hash THEN
      RAISE EXCEPTION 'Credit-note issue idempotency key conflicts with a different journal payload'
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
      p_company_id,v_period_id,v_credit_note.credit_note_date,
      'Customer credit note '||v_credit_note.credit_note_number,
      v_credit_note.credit_note_number,'sales_credit_notes','credit_note_issue',p_credit_note_id,
      v_credit_note.currency_code,1,v_credit_total,v_credit_total,'draft',
      'sales-credit-note-issue:'||p_credit_note_id::text,v_request_hash,v_user_id
    ) RETURNING id INTO v_journal_id;

    INSERT INTO public.journal_lines(
      company_id,journal_entry_id,account_id,line_number,description,debit,credit
    ) VALUES
      (p_company_id,v_journal_id,v_contract_liability_account_id,1,
       'Reduce contract liability - '||v_credit_note.credit_note_number,v_credit_total,0),
      (p_company_id,v_journal_id,v_receivable_account_id,2,
       'Reduce customer receivable - '||v_credit_note.credit_note_number,0,v_credit_total);

    v_journal_number := private.post_journal_entry(v_journal_id);
  END IF;

  INSERT INTO private.sales_credit_note_lifecycle_context(
    transaction_id,company_id,credit_note_id,actor_user_id,target_status
  ) VALUES(txid_current(),p_company_id,p_credit_note_id,v_user_id,'issued')
  ON CONFLICT(transaction_id,company_id,credit_note_id)
  DO UPDATE SET actor_user_id=excluded.actor_user_id,target_status=excluded.target_status;

  UPDATE public.sales_credit_notes
  SET status='issued',issued_journal_entry_id=v_journal_id,updated_at=now()
  WHERE company_id=p_company_id AND id=p_credit_note_id AND status='draft';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Credit note status changed while it was being issued';
  END IF;

  DELETE FROM private.sales_credit_note_lifecycle_context
  WHERE transaction_id=txid_current() AND company_id=p_company_id
    AND credit_note_id=p_credit_note_id AND actor_user_id=v_user_id;

  INSERT INTO public.audit_logs(
    company_id,actor_user_id,action,entity_table,entity_id,old_values,new_values
  ) VALUES (
    p_company_id,v_user_id,'sales_credit_note.issued','sales_credit_notes',p_credit_note_id::text,
    jsonb_build_object('status','draft'),
    jsonb_build_object('status','issued','journal_entry_id',v_journal_id,
      'journal_number',v_journal_number,'total',v_credit_total,
      'currency',v_credit_note.currency_code,'invoice_id',v_invoice.id)
  );

  RETURN v_journal_number;
END;
$$;

REVOKE ALL ON FUNCTION private.issue_sales_credit_note(uuid,uuid) FROM public,anon;
GRANT EXECUTE ON FUNCTION private.issue_sales_credit_note(uuid,uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.issue_sales_credit_note(
  p_company_id uuid,
  p_credit_note_id uuid
)
RETURNS text
LANGUAGE sql
SECURITY INVOKER
SET search_path = ''
AS $$
  SELECT private.issue_sales_credit_note(p_company_id,p_credit_note_id);
$$;

REVOKE ALL ON FUNCTION public.issue_sales_credit_note(uuid,uuid) FROM public,anon;
GRANT EXECUTE ON FUNCTION public.issue_sales_credit_note(uuid,uuid) TO authenticated;

COMMENT ON FUNCTION public.issue_sales_credit_note(uuid,uuid) IS
  'Issues a customer credit note atomically, validates the remaining original invoice value and open accounting period, posts a debit to Contract Liabilities and credit to Trade Receivables, and retains immutable audit history.'
