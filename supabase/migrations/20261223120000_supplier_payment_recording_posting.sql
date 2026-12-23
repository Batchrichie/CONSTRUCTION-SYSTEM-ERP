-- Phase 9.3: supplier payment capture and controlled GL posting.
-- Payments reduce Trade Payables when posted. Allocation to individual bills is Phase 9.4.

CREATE TABLE public.supplier_payments (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE RESTRICT,
  payment_number text NOT NULL CHECK (length(btrim(payment_number)) BETWEEN 1 AND 40),
  supplier_party_id uuid NOT NULL,
  payment_date date NOT NULL DEFAULT current_date,
  currency_code char(3) NOT NULL DEFAULT 'GHS'
    CHECK (currency_code ~ '^[A-Z]{3}$'),
  amount numeric NOT NULL CHECK (
    amount > 0 AND amount = round(amount,4)
    AND amount <= 9999999999999999.9999
  ),
  payment_method text NOT NULL CHECK (
    payment_method IN ('cash','bank','mobile_money')
  ),
  payment_account_id uuid NOT NULL,
  external_reference text CHECK (
    external_reference IS NULL OR length(btrim(external_reference)) <= 120
  ),
  notes text CHECK (notes IS NULL OR length(notes) <= 1000),
  status text NOT NULL DEFAULT 'draft' CHECK (status IN ('draft','posted')),
  posted_journal_entry_id uuid,
  created_by uuid NOT NULL DEFAULT auth.uid() REFERENCES auth.users(id) ON DELETE RESTRICT,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (company_id,id),
  UNIQUE (company_id,payment_number),
  FOREIGN KEY (company_id,supplier_party_id)
    REFERENCES public.business_parties(company_id,id) ON DELETE RESTRICT,
  FOREIGN KEY (company_id,payment_account_id)
    REFERENCES public.chart_of_accounts(company_id,id) ON DELETE RESTRICT,
  FOREIGN KEY (company_id,posted_journal_entry_id)
    REFERENCES public.journal_entries(company_id,id) ON DELETE RESTRICT,
  CHECK (
    (status='draft' AND posted_journal_entry_id IS NULL)
    OR (status='posted' AND posted_journal_entry_id IS NOT NULL)
  )
);

CREATE UNIQUE INDEX supplier_payments_posted_journal_unique
  ON public.supplier_payments(company_id,posted_journal_entry_id)
  WHERE posted_journal_entry_id IS NOT NULL;
CREATE INDEX supplier_payments_company_supplier_date_idx
  ON public.supplier_payments(company_id,supplier_party_id,payment_date DESC);
CREATE INDEX supplier_payments_company_status_date_idx
  ON public.supplier_payments(company_id,status,payment_date DESC);

CREATE TRIGGER supplier_payments_assign_reference
BEFORE INSERT ON public.supplier_payments
FOR EACH ROW EXECUTE FUNCTION private.assign_company_reference('payment_number','SPY');

CREATE TRIGGER supplier_payments_touch_updated_at
BEFORE UPDATE ON public.supplier_payments
FOR EACH ROW EXECUTE FUNCTION private.touch_commercial_updated_at();

CREATE OR REPLACE FUNCTION private.validate_supplier_payment_links()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_base_currency char(3);
  v_expected_subtype text;
BEGIN
  SELECT c.base_currency INTO v_base_currency
  FROM public.companies c WHERE c.id=NEW.company_id;
  IF v_base_currency IS NULL THEN
    RAISE EXCEPTION 'Supplier payment company was not found' USING errcode='23503';
  END IF;
  IF NEW.currency_code<>v_base_currency THEN
    RAISE EXCEPTION 'Supplier payment currency must match the company base currency until foreign-currency payments are supported'
      USING errcode='22023';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.business_parties p
    WHERE p.company_id=NEW.company_id AND p.id=NEW.supplier_party_id
      AND p.is_supplier AND p.status='active'
  ) THEN
    RAISE EXCEPTION 'Payment supplier must be an active supplier in this company'
      USING errcode='23514';
  END IF;
  v_expected_subtype := CASE NEW.payment_method
    WHEN 'cash' THEN 'cash'
    WHEN 'bank' THEN 'bank'
    WHEN 'mobile_money' THEN 'mobile_money'
  END;
  IF NOT EXISTS (
    SELECT 1 FROM public.chart_of_accounts a
    WHERE a.company_id=NEW.company_id AND a.id=NEW.payment_account_id
      AND a.account_type='asset' AND a.account_subtype=v_expected_subtype
      AND a.is_active AND a.is_postable
  ) THEN
    RAISE EXCEPTION 'Payment account must be an active postable Cash, Bank or Mobile Money account matching the payment method'
      USING errcode='23514';
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION private.validate_supplier_payment_links()
  FROM PUBLIC,anon,authenticated;
CREATE TRIGGER supplier_payments_validate_links
BEFORE INSERT OR UPDATE OF company_id,supplier_party_id,currency_code,payment_method,payment_account_id
ON public.supplier_payments
FOR EACH ROW EXECUTE FUNCTION private.validate_supplier_payment_links();

CREATE TABLE public.supplier_payment_status_history (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE RESTRICT,
  payment_id uuid NOT NULL,
  from_status text CHECK (from_status IS NULL OR from_status IN ('draft','posted')),
  to_status text NOT NULL CHECK (to_status IN ('draft','posted')),
  note text,
  changed_by uuid REFERENCES auth.users(id) ON DELETE RESTRICT,
  changed_at timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (company_id,payment_id)
    REFERENCES public.supplier_payments(company_id,id) ON DELETE RESTRICT
);
CREATE INDEX supplier_payment_status_history_payment_idx
  ON public.supplier_payment_status_history(company_id,payment_id,changed_at DESC);

CREATE TABLE private.supplier_payment_lifecycle_context (
  transaction_id bigint NOT NULL,
  company_id uuid NOT NULL,
  payment_id uuid NOT NULL,
  actor_user_id uuid NOT NULL,
  target_status text NOT NULL CHECK (target_status='posted'),
  PRIMARY KEY(transaction_id,company_id,payment_id)
);
REVOKE ALL ON private.supplier_payment_lifecycle_context FROM PUBLIC,anon,authenticated;

CREATE OR REPLACE FUNCTION private.guard_supplier_payment_write()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF TG_OP='DELETE' THEN
    RAISE EXCEPTION 'Supplier payment records cannot be deleted'
      USING errcode='23514';
  END IF;
  IF TG_OP='UPDATE' THEN
    IF NEW.status IS DISTINCT FROM OLD.status THEN
      IF NOT EXISTS (
        SELECT 1 FROM private.supplier_payment_lifecycle_context c
        WHERE c.transaction_id=txid_current()
          AND c.company_id=NEW.company_id AND c.payment_id=NEW.id
          AND c.actor_user_id=auth.uid() AND c.target_status=NEW.status
      ) THEN
        RAISE EXCEPTION 'Supplier payment status can only change through the controlled posting workflow'
          USING errcode='42501';
      END IF;
      IF (to_jsonb(NEW)-'status'-'posted_journal_entry_id'-'updated_at')
         IS DISTINCT FROM
         (to_jsonb(OLD)-'status'-'posted_journal_entry_id'-'updated_at') THEN
        RAISE EXCEPTION 'Supplier payment details cannot be changed during posting'
          USING errcode='23514';
      END IF;
    ELSIF OLD.status<>'draft' THEN
      RAISE EXCEPTION 'Only draft supplier payments can be edited'
        USING errcode='23514';
    END IF;
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION private.guard_supplier_payment_write()
  FROM PUBLIC,anon,authenticated;
CREATE TRIGGER supplier_payments_guard_write
BEFORE UPDATE OR DELETE ON public.supplier_payments
FOR EACH ROW EXECUTE FUNCTION private.guard_supplier_payment_write();

CREATE OR REPLACE FUNCTION private.record_supplier_payment_status()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF TG_OP='INSERT' THEN
    INSERT INTO public.supplier_payment_status_history(
      company_id,payment_id,from_status,to_status,note,changed_by
    ) VALUES(NEW.company_id,NEW.id,NULL,NEW.status,'Supplier payment draft created',auth.uid());
  ELSIF NEW.status IS DISTINCT FROM OLD.status THEN
    INSERT INTO public.supplier_payment_status_history(
      company_id,payment_id,from_status,to_status,note,changed_by
    ) VALUES(NEW.company_id,NEW.id,OLD.status,NEW.status,
      'Supplier payment posted to the general ledger',auth.uid());
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION private.record_supplier_payment_status()
  FROM PUBLIC,anon,authenticated;
CREATE TRIGGER supplier_payments_record_status
AFTER INSERT OR UPDATE OF status ON public.supplier_payments
FOR EACH ROW EXECUTE FUNCTION private.record_supplier_payment_status();

CREATE OR REPLACE FUNCTION private.guard_supplier_payment_history_write()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  RAISE EXCEPTION 'Supplier payment status history is immutable'
    USING errcode='42501';
END;
$$;
REVOKE ALL ON FUNCTION private.guard_supplier_payment_history_write()
  FROM PUBLIC,anon,authenticated;
CREATE TRIGGER supplier_payment_history_immutable
BEFORE UPDATE OR DELETE ON public.supplier_payment_status_history
FOR EACH ROW EXECUTE FUNCTION private.guard_supplier_payment_history_write();

ALTER TABLE public.supplier_payments ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.supplier_payment_status_history ENABLE ROW LEVEL SECURITY;

INSERT INTO public.permissions(code,module,description) VALUES
  ('supplier_payments.read','supplier_payments','View supplier payments and payment history'),
  ('supplier_payments.manage','supplier_payments','Create and maintain draft supplier payments'),
  ('supplier_payments.post','supplier_payments','Post supplier payments to Cash, Bank or Mobile Money and Trade Payables')
ON CONFLICT (code) DO NOTHING;

INSERT INTO public.role_permissions(role_id,permission_id)
SELECT r.id,p.id
FROM public.roles r
JOIN public.permissions p ON
  (p.code='supplier_payments.read' AND r.code IN
    ('owner','admin','accountant','procurement_officer','project_manager','viewer'))
  OR
  (p.code='supplier_payments.manage' AND r.code IN ('owner','admin','accountant'))
  OR
  (p.code='supplier_payments.post' AND r.code='accountant')
ON CONFLICT DO NOTHING;

CREATE POLICY supplier_payments_read ON public.supplier_payments
FOR SELECT TO authenticated
USING ((SELECT private.has_company_permission(company_id,'supplier_payments.read')));
CREATE POLICY supplier_payments_insert_draft ON public.supplier_payments
FOR INSERT TO authenticated
WITH CHECK (
  status='draft' AND posted_journal_entry_id IS NULL
  AND created_by=auth.uid()
  AND (SELECT private.has_company_permission(company_id,'supplier_payments.manage'))
);
CREATE POLICY supplier_payments_update_draft ON public.supplier_payments
FOR UPDATE TO authenticated
USING (
  status='draft'
  AND (SELECT private.has_company_permission(company_id,'supplier_payments.manage'))
)
WITH CHECK (
  status='draft'
  AND (SELECT private.has_company_permission(company_id,'supplier_payments.manage'))
);
CREATE POLICY supplier_payment_history_read ON public.supplier_payment_status_history
FOR SELECT TO authenticated
USING ((SELECT private.has_company_permission(company_id,'supplier_payments.read')));

REVOKE ALL ON public.supplier_payments,public.supplier_payment_status_history
  FROM anon,authenticated;
GRANT SELECT ON public.supplier_payments,public.supplier_payment_status_history TO authenticated;
GRANT INSERT (
  company_id,supplier_party_id,payment_date,currency_code,amount,
  payment_method,payment_account_id,external_reference,notes
) ON public.supplier_payments TO authenticated;
GRANT UPDATE (
  supplier_party_id,payment_date,currency_code,amount,payment_method,
  payment_account_id,external_reference,notes
) ON public.supplier_payments TO authenticated;

CREATE OR REPLACE FUNCTION private.post_supplier_payment(
  p_company_id uuid,
  p_payment_id uuid
)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_payment public.supplier_payments%ROWTYPE;
  v_company_currency char(3);
  v_period_id uuid;
  v_payables_account_id uuid;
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
  IF NOT private.has_company_permission(p_company_id,'supplier_payments.post')
     OR NOT private.has_company_permission(p_company_id,'accounting.post') THEN
    RAISE EXCEPTION 'You do not have permission to post supplier payments for this company'
      USING errcode='42501';
  END IF;

  SELECT * INTO v_payment
  FROM public.supplier_payments p
  WHERE p.company_id=p_company_id AND p.id=p_payment_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Supplier payment not found for this company' USING errcode='P0002';
  END IF;
  IF v_payment.status='posted' THEN
    SELECT j.journal_number INTO v_journal_number
    FROM public.journal_entries j
    WHERE j.company_id=p_company_id AND j.id=v_payment.posted_journal_entry_id
      AND j.status='posted';
    IF v_journal_number IS NULL THEN
      RAISE EXCEPTION 'Posted supplier payment is missing its linked posted journal';
    END IF;
    RETURN v_journal_number;
  END IF;
  IF v_payment.status<>'draft' THEN
    RAISE EXCEPTION 'Only draft supplier payments can be posted' USING errcode='22023';
  END IF;

  SELECT c.base_currency INTO v_company_currency
  FROM public.companies c WHERE c.id=p_company_id;
  IF v_payment.currency_code<>v_company_currency THEN
    RAISE EXCEPTION 'Supplier payment currency must match the company base currency until foreign-currency payments are supported'
      USING errcode='22023';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.business_parties p
    WHERE p.company_id=p_company_id AND p.id=v_payment.supplier_party_id
      AND p.is_supplier AND p.status='active'
  ) THEN
    RAISE EXCEPTION 'Supplier must remain active in this company' USING errcode='23514';
  END IF;

  v_expected_subtype := CASE v_payment.payment_method
    WHEN 'cash' THEN 'cash'
    WHEN 'bank' THEN 'bank'
    WHEN 'mobile_money' THEN 'mobile_money'
  END;
  SELECT * INTO v_payment_account
  FROM public.chart_of_accounts a
  WHERE a.company_id=p_company_id AND a.id=v_payment.payment_account_id
    AND a.account_type='asset' AND a.account_subtype=v_expected_subtype
    AND a.is_active AND a.is_postable
  FOR SHARE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Payment account must remain active, postable and match the selected payment method'
      USING errcode='23514';
  END IF;

  SELECT a.id INTO v_payables_account_id
  FROM public.chart_of_accounts a
  WHERE a.company_id=p_company_id AND a.account_code='2110'
    AND a.account_type='liability' AND a.account_subtype='trade_payables'
    AND a.is_control_account AND a.is_active AND a.is_postable;
  IF v_payables_account_id IS NULL THEN
    RAISE EXCEPTION 'Active Trade Payables control account (2110) is not configured';
  END IF;

  SELECT p.id INTO v_period_id
  FROM public.accounting_periods p
  JOIN public.fiscal_years fy ON fy.company_id=p.company_id AND fy.id=p.fiscal_year_id
  WHERE p.company_id=p_company_id
    AND v_payment.payment_date BETWEEN p.start_date AND p.end_date
    AND p.status='open' AND fy.status='open'
  LIMIT 1;
  IF v_period_id IS NULL THEN
    RAISE EXCEPTION 'No open accounting period covers the supplier payment date';
  END IF;

  v_request_hash := md5(jsonb_build_object(
    'payment_id',p_payment_id,'payment_number',v_payment.payment_number,
    'payment_date',v_payment.payment_date,'supplier_id',v_payment.supplier_party_id,
    'currency',v_payment.currency_code,'amount',v_payment.amount,
    'payment_method',v_payment.payment_method,'payment_account_id',v_payment.payment_account_id,
    'payables_account_id',v_payables_account_id
  )::text);

  SELECT j.id,j.request_hash,j.journal_number
  INTO v_journal_id,v_existing_hash,v_journal_number
  FROM public.journal_entries j
  WHERE j.company_id=p_company_id
    AND j.idempotency_key='supplier-payment-post:'||p_payment_id::text;
  IF v_journal_id IS NOT NULL THEN
    IF v_existing_hash IS DISTINCT FROM v_request_hash THEN
      RAISE EXCEPTION 'Supplier payment posting idempotency key conflicts with a different journal payload'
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
      p_company_id,v_period_id,v_payment.payment_date,
      'Supplier payment '||v_payment.payment_number,
      coalesce(nullif(btrim(v_payment.external_reference),''),v_payment.payment_number),
      'supplier_payments','supplier_payment',p_payment_id,
      v_payment.currency_code,1,v_payment.amount,v_payment.amount,'draft',
      'supplier-payment-post:'||p_payment_id::text,v_request_hash,v_user_id
    ) RETURNING id INTO v_journal_id;

    INSERT INTO public.journal_lines(
      company_id,journal_entry_id,account_id,line_number,description,debit,credit
    ) VALUES
      (p_company_id,v_journal_id,v_payables_account_id,1,
       'Reduce Trade Payables - '||v_payment.payment_number,v_payment.amount,0),
      (p_company_id,v_journal_id,v_payment.payment_account_id,2,
       'Supplier payment disbursed - '||v_payment.payment_number,0,v_payment.amount);
    v_journal_number := private.post_journal_entry(v_journal_id);
  END IF;

  INSERT INTO private.supplier_payment_lifecycle_context(
    transaction_id,company_id,payment_id,actor_user_id,target_status
  ) VALUES(txid_current(),p_company_id,p_payment_id,v_user_id,'posted')
  ON CONFLICT(transaction_id,company_id,payment_id)
  DO UPDATE SET actor_user_id=excluded.actor_user_id,target_status=excluded.target_status;

  UPDATE public.supplier_payments
  SET status='posted',posted_journal_entry_id=v_journal_id,updated_at=now()
  WHERE company_id=p_company_id AND id=p_payment_id AND status='draft';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Supplier payment status changed while posting was being recorded';
  END IF;

  DELETE FROM private.supplier_payment_lifecycle_context
  WHERE transaction_id=txid_current() AND company_id=p_company_id
    AND payment_id=p_payment_id AND actor_user_id=v_user_id;

  INSERT INTO public.audit_logs(
    company_id,actor_user_id,action,entity_table,entity_id,old_values,new_values
  ) VALUES (
    p_company_id,v_user_id,'supplier_payment.posted','supplier_payments',p_payment_id::text,
    jsonb_build_object('status','draft'),
    jsonb_build_object('status','posted','journal_entry_id',v_journal_id,
      'journal_number',v_journal_number,'amount',v_payment.amount,
      'currency',v_payment.currency_code,'payment_method',v_payment.payment_method)
  );
  RETURN v_journal_number;
END;
$$;

REVOKE ALL ON FUNCTION private.post_supplier_payment(uuid,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION private.post_supplier_payment(uuid,uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.post_supplier_payment(
  p_company_id uuid,
  p_payment_id uuid
)
RETURNS text
LANGUAGE sql
SECURITY INVOKER
SET search_path = ''
AS $$
  SELECT private.post_supplier_payment(p_company_id,p_payment_id);
$$;
REVOKE ALL ON FUNCTION public.post_supplier_payment(uuid,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.post_supplier_payment(uuid,uuid) TO authenticated;

COMMENT ON TABLE public.supplier_payments IS
  'Company-scoped supplier cash, bank and mobile-money payment drafts. Posting debits Trade Payables and credits the selected cash/bank/mobile-money account; bill allocation is a separate workflow.';
COMMENT ON TABLE public.supplier_payment_status_history IS
  'Append-only supplier payment lifecycle history.';
COMMENT ON FUNCTION public.post_supplier_payment(uuid,uuid) IS
  'Posts a supplier payment atomically: debit Trade Payables (2110), credit the selected Cash/Bank/MoMo account; enforces company permissions, open period, active supplier/account, idempotency and immutable history. Does not allocate to individual bills.';
