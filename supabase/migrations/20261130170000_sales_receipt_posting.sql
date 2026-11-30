-- Phase 8.5 Step 2: controlled customer receipt posting.
-- Posting debits the selected cash/bank/mobile-money asset and credits Trade Receivables.
-- Invoice allocation remains a separate later step.

ALTER TABLE public.sales_receipts
  ADD COLUMN posted_journal_entry_id uuid;

ALTER TABLE public.sales_receipts
  ADD CONSTRAINT sales_receipts_posted_journal_fk
    FOREIGN KEY (company_id,posted_journal_entry_id)
    REFERENCES public.journal_entries(company_id,id) ON DELETE RESTRICT;

CREATE UNIQUE INDEX sales_receipts_posted_journal_unique
  ON public.sales_receipts(company_id,posted_journal_entry_id)
  WHERE posted_journal_entry_id IS NOT NULL;

-- Permit the controlled posting RPC to set the journal link in the same status transition.
CREATE OR REPLACE FUNCTION private.guard_sales_receipt_write()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF TG_OP='DELETE' THEN
    RAISE EXCEPTION 'Customer receipt records cannot be deleted; use the controlled cancellation workflow'
      USING errcode='23514';
  END IF;

  IF TG_OP='UPDATE' THEN
    IF new.status IS DISTINCT FROM old.status THEN
      IF NOT EXISTS (
        SELECT 1 FROM private.sales_receipt_lifecycle_context c
        WHERE c.transaction_id=txid_current()
          AND c.company_id=new.company_id
          AND c.receipt_id=new.id
          AND c.actor_user_id=auth.uid()
          AND c.target_status=new.status
      ) THEN
        RAISE EXCEPTION 'Receipt status can only change through the controlled receipt lifecycle'
          USING errcode='42501';
      END IF;
      IF (to_jsonb(new)-'status'-'updated_at'-'posted_journal_entry_id') IS DISTINCT FROM
         (to_jsonb(old)-'status'-'updated_at'-'posted_journal_entry_id') THEN
        RAISE EXCEPTION 'Receipt details cannot be changed during a lifecycle transition'
          USING errcode='23514';
      END IF;
    ELSIF old.status<>'draft' THEN
      RAISE EXCEPTION 'Only draft customer receipts can be edited'
        USING errcode='23514';
    END IF;
  END IF;

  RETURN new;
END;
$$;

REVOKE ALL ON FUNCTION private.guard_sales_receipt_write()
  FROM public,anon,authenticated;

INSERT INTO public.permissions(code,module,description) VALUES
  ('sales_receipts.post','sales_receipts','Post customer receipts to cash, bank or mobile money and Trade Receivables')
ON CONFLICT (code) DO NOTHING;

INSERT INTO public.role_permissions(role_id,permission_id)
SELECT r.id,p.id
FROM public.roles r
JOIN public.permissions p ON p.code='sales_receipts.post'
WHERE r.code='accountant'
ON CONFLICT DO NOTHING;

CREATE OR REPLACE FUNCTION private.record_sales_receipt_status_update()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF new.status IS DISTINCT FROM old.status THEN
    INSERT INTO public.sales_receipt_status_history(
      company_id,receipt_id,from_status,to_status,note,changed_by
    ) VALUES (
      new.company_id,new.id,old.status,new.status,
      CASE new.status WHEN 'posted' THEN 'Receipt posted to the general ledger'
        WHEN 'cancelled' THEN 'Receipt cancelled' ELSE NULL END,
      auth.uid()
    );
  END IF;
  RETURN new;
END;
$$;

REVOKE ALL ON FUNCTION private.record_sales_receipt_status_update()
  FROM public,anon,authenticated;

CREATE TRIGGER sales_receipts_record_status_transition
AFTER UPDATE OF status ON public.sales_receipts
FOR EACH ROW
WHEN (old.status IS DISTINCT FROM new.status)
EXECUTE FUNCTION private.record_sales_receipt_status_update();

-- Receipt journals cannot be reversed through the generic journal API.
-- A later receipt-cancellation step will add its own transaction-scoped context.
CREATE OR REPLACE FUNCTION private.guard_sales_receipt_journal_reversal()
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

  IF v_source_module='sales_receipts' AND v_source_type='customer_receipt'
     AND NOT EXISTS (
       SELECT 1 FROM private.sales_receipt_lifecycle_context c
       WHERE c.transaction_id=txid_current()
         AND c.company_id=new.company_id
         AND c.receipt_id=v_source_id
         AND c.actor_user_id=auth.uid()
         AND c.target_status='cancelled'
     ) THEN
    RAISE EXCEPTION 'Customer receipt journals can only be reversed through receipt cancellation'
      USING errcode='42501';
  END IF;
  RETURN new;
END;
$$;

REVOKE ALL ON FUNCTION private.guard_sales_receipt_journal_reversal()
  FROM public,anon,authenticated;

CREATE TRIGGER journal_entries_guard_sales_receipt_reversal
BEFORE INSERT ON public.journal_entries
FOR EACH ROW EXECUTE FUNCTION private.guard_sales_receipt_journal_reversal();

CREATE OR REPLACE FUNCTION private.post_sales_receipt(
  p_company_id uuid,
  p_receipt_id uuid
)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_receipt public.sales_receipts%ROWTYPE;
  v_company_currency char(3);
  v_period_id uuid;
  v_receivable_account_id uuid;
  v_payment_account public.chart_of_accounts%ROWTYPE;
  v_journal_id uuid;
  v_journal_number text;
  v_existing_hash text;
  v_request_hash text;
  v_expected_subtype text;
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Authentication is required' USING errcode='28000';
  END IF;
  IF NOT private.has_company_permission(p_company_id,'sales_receipts.post')
     OR NOT private.has_company_permission(p_company_id,'accounting.post') THEN
    RAISE EXCEPTION 'You do not have permission to post customer receipts for this company'
      USING errcode='42501';
  END IF;

  SELECT * INTO v_receipt
  FROM public.sales_receipts r
  WHERE r.company_id=p_company_id AND r.id=p_receipt_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Customer receipt not found for this company' USING errcode='P0002';
  END IF;

  IF v_receipt.status='posted' THEN
    SELECT j.journal_number INTO v_journal_number
    FROM public.journal_entries j
    WHERE j.company_id=p_company_id AND j.id=v_receipt.posted_journal_entry_id
      AND j.status='posted';
    IF v_journal_number IS NULL THEN
      RAISE EXCEPTION 'Posted receipt is missing its linked posted journal';
    END IF;
    RETURN v_journal_number;
  END IF;
  IF v_receipt.status<>'draft' THEN
    RAISE EXCEPTION 'Only draft customer receipts can be posted' USING errcode='22023';
  END IF;

  SELECT c.base_currency INTO v_company_currency
  FROM public.companies c WHERE c.id=p_company_id;
  IF v_receipt.currency_code<>v_company_currency THEN
    RAISE EXCEPTION 'Receipt currency must match the company base currency until foreign-currency receipts are supported'
      USING errcode='22023';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.business_parties p
    WHERE p.company_id=p_company_id AND p.id=v_receipt.customer_party_id
      AND p.is_customer AND p.status='active'
  ) THEN
    RAISE EXCEPTION 'Receipt customer must remain active in this company' USING errcode='23514';
  END IF;

  v_expected_subtype := CASE v_receipt.payment_method
    WHEN 'cash' THEN 'cash'
    WHEN 'bank' THEN 'bank'
    WHEN 'mobile_money' THEN 'mobile_money'
  END;

  SELECT * INTO v_payment_account
  FROM public.chart_of_accounts a
  WHERE a.company_id=p_company_id AND a.id=v_receipt.payment_account_id
    AND a.account_type='asset' AND a.account_subtype=v_expected_subtype
    AND a.is_active AND a.is_postable
  FOR SHARE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Receipt payment account must remain active, postable and match its payment method'
      USING errcode='23514';
  END IF;

  SELECT a.id INTO v_receivable_account_id
  FROM public.chart_of_accounts a
  WHERE a.company_id=p_company_id AND a.account_code='1140'
    AND a.account_type='asset' AND a.account_subtype='trade_receivables'
    AND a.is_active AND a.is_postable;

  IF v_receivable_account_id IS NULL THEN
    RAISE EXCEPTION 'Active Trade Receivables control account (1140) is not configured';
  END IF;

  SELECT p.id INTO v_period_id
  FROM public.accounting_periods p
  JOIN public.fiscal_years fy
    ON fy.company_id=p.company_id AND fy.id=p.fiscal_year_id
  WHERE p.company_id=p_company_id
    AND v_receipt.receipt_date BETWEEN p.start_date AND p.end_date
    AND p.status='open' AND fy.status='open'
  LIMIT 1;

  IF v_period_id IS NULL THEN
    RAISE EXCEPTION 'No open accounting period covers the receipt date';
  END IF;

  v_request_hash := md5(jsonb_build_object(
    'receipt_id',p_receipt_id,'receipt_number',v_receipt.receipt_number,
    'receipt_date',v_receipt.receipt_date,'currency',v_receipt.currency_code,
    'amount',v_receipt.amount,'payment_method',v_receipt.payment_method,
    'payment_account_id',v_receipt.payment_account_id,
    'receivable_account_id',v_receivable_account_id
  )::text);

  SELECT j.id,j.request_hash,j.journal_number
  INTO v_journal_id,v_existing_hash,v_journal_number
  FROM public.journal_entries j
  WHERE j.company_id=p_company_id
    AND j.idempotency_key='sales-receipt-post:'||p_receipt_id::text;

  IF v_journal_id IS NOT NULL THEN
    IF v_existing_hash IS DISTINCT FROM v_request_hash THEN
      RAISE EXCEPTION 'Receipt posting idempotency key conflicts with a different journal payload'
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
      p_company_id,v_period_id,v_receipt.receipt_date,
      'Customer receipt '||v_receipt.receipt_number,
      coalesce(nullif(btrim(v_receipt.external_reference),''),v_receipt.receipt_number),
      'sales_receipts','customer_receipt',p_receipt_id,
      v_receipt.currency_code,1,v_receipt.amount,v_receipt.amount,'draft',
      'sales-receipt-post:'||p_receipt_id::text,v_request_hash,v_user_id
    ) RETURNING id INTO v_journal_id;

    INSERT INTO public.journal_lines(
      company_id,journal_entry_id,account_id,line_number,description,debit,credit
    ) VALUES
      (p_company_id,v_journal_id,v_receipt.payment_account_id,1,
       'Receipt received - '||v_receipt.receipt_number,v_receipt.amount,0),
      (p_company_id,v_journal_id,v_receivable_account_id,2,
       'Reduce customer receivable - '||v_receipt.receipt_number,0,v_receipt.amount);

    v_journal_number := private.post_journal_entry(v_journal_id);
  END IF;

  INSERT INTO private.sales_receipt_lifecycle_context(
    transaction_id,company_id,receipt_id,actor_user_id,target_status
  ) VALUES(txid_current(),p_company_id,p_receipt_id,v_user_id,'posted')
  ON CONFLICT(transaction_id,company_id,receipt_id)
  DO UPDATE SET actor_user_id=excluded.actor_user_id,target_status=excluded.target_status;

  UPDATE public.sales_receipts
  SET status='posted',posted_journal_entry_id=v_journal_id,updated_at=now()
  WHERE company_id=p_company_id AND id=p_receipt_id AND status='draft';

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Receipt status changed while it was being posted';
  END IF;

  DELETE FROM private.sales_receipt_lifecycle_context
  WHERE transaction_id=txid_current() AND company_id=p_company_id
    AND receipt_id=p_receipt_id AND actor_user_id=v_user_id;

  INSERT INTO public.audit_logs(
    company_id,actor_user_id,action,entity_table,entity_id,old_values,new_values
  ) VALUES (
    p_company_id,v_user_id,'sales_receipt.posted','sales_receipts',p_receipt_id::text,
    jsonb_build_object('status','draft'),
    jsonb_build_object('status','posted','journal_entry_id',v_journal_id,
      'journal_number',v_journal_number,'amount',v_receipt.amount,
      'currency',v_receipt.currency_code,'payment_method',v_receipt.payment_method)
  );

  RETURN v_journal_number;
END;
$$;

REVOKE ALL ON FUNCTION private.post_sales_receipt(uuid,uuid) FROM public,anon;
GRANT EXECUTE ON FUNCTION private.post_sales_receipt(uuid,uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.post_sales_receipt(
  p_company_id uuid,
  p_receipt_id uuid
)
RETURNS text
LANGUAGE sql
SECURITY INVOKER
SET search_path = ''
AS $$
  SELECT private.post_sales_receipt(p_company_id,p_receipt_id);
$$;

REVOKE ALL ON FUNCTION public.post_sales_receipt(uuid,uuid) FROM public,anon;
GRANT EXECUTE ON FUNCTION public.post_sales_receipt(uuid,uuid) TO authenticated;

COMMENT ON FUNCTION public.post_sales_receipt(uuid,uuid) IS
  'Posts a customer receipt atomically: debit the selected Cash/Bank/MoMo account and credit Trade Receivables. Enforces company permissions, open period, active account/customer, idempotency and immutable receipt history. Does not allocate to individual invoices.';
