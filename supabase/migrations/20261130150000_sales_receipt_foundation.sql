-- Phase 8.5 Step 1: customer receipt data foundation.
-- Receipt capture is non-posting. Invoice allocation and GL posting are separate steps.

CREATE TABLE public.sales_receipts (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE RESTRICT,
  receipt_number text NOT NULL CHECK (length(btrim(receipt_number)) BETWEEN 1 AND 40),
  customer_party_id uuid NOT NULL,
  receipt_date date NOT NULL DEFAULT current_date,
  currency_code char(3) NOT NULL DEFAULT 'GHS',
  amount numeric(20,4) NOT NULL CHECK (
    amount > 0 AND amount = round(amount,4)
  ),
  payment_method text NOT NULL CHECK (
    payment_method IN ('cash','bank','mobile_money')
  ),
  payment_account_id uuid NOT NULL,
  external_reference text CHECK (
    external_reference IS NULL OR length(btrim(external_reference)) <= 120
  ),
  notes text CHECK (notes IS NULL OR length(notes) <= 1000),
  status text NOT NULL DEFAULT 'draft' CHECK (
    status IN ('draft','posted','cancelled')
  ),
  created_by uuid NOT NULL DEFAULT auth.uid() REFERENCES auth.users(id) ON DELETE RESTRICT,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (company_id,id),
  UNIQUE (company_id,receipt_number),
  FOREIGN KEY (company_id,customer_party_id)
    REFERENCES public.business_parties(company_id,id) ON DELETE RESTRICT,
  FOREIGN KEY (company_id,payment_account_id)
    REFERENCES public.chart_of_accounts(company_id,id) ON DELETE RESTRICT
);

CREATE INDEX sales_receipts_company_customer_date_idx
  ON public.sales_receipts(company_id,customer_party_id,receipt_date DESC);
CREATE INDEX sales_receipts_company_status_date_idx
  ON public.sales_receipts(company_id,status,receipt_date DESC);

INSERT INTO private.company_reference_sequences(company_id,sequence_key,next_value)
SELECT company_id,'sales_receipts',
       coalesce(max((regexp_match(receipt_number,'^RCT-([0-9]+)$'))[1]::bigint),0)+1
FROM public.sales_receipts
GROUP BY company_id
ON CONFLICT (company_id,sequence_key)
DO UPDATE SET next_value = greatest(
  private.company_reference_sequences.next_value,excluded.next_value
);

CREATE TRIGGER sales_receipts_assign_reference
BEFORE INSERT ON public.sales_receipts
FOR EACH ROW EXECUTE FUNCTION private.assign_company_reference('receipt_number','RCT');

CREATE TABLE public.sales_receipt_status_history (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE RESTRICT,
  receipt_id uuid NOT NULL,
  from_status text,
  to_status text NOT NULL CHECK (to_status IN ('draft','posted','cancelled')),
  note text,
  changed_by uuid REFERENCES auth.users(id) ON DELETE RESTRICT,
  changed_at timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (company_id,receipt_id)
    REFERENCES public.sales_receipts(company_id,id) ON DELETE RESTRICT
);

CREATE OR REPLACE FUNCTION private.validate_sales_receipt_links()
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
  FROM public.companies c WHERE c.id=new.company_id;

  IF v_base_currency IS NULL THEN
    RAISE EXCEPTION 'Receipt company was not found' USING errcode='23503';
  END IF;

  IF new.currency_code<>v_base_currency THEN
    RAISE EXCEPTION 'Receipt currency must match the company base currency until foreign-currency receipts are supported'
      USING errcode='22023';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.business_parties p
    WHERE p.company_id=new.company_id
      AND p.id=new.customer_party_id
      AND p.is_customer AND p.status='active'
  ) THEN
    RAISE EXCEPTION 'Receipt customer must be an active customer in this company'
      USING errcode='23514';
  END IF;

  v_expected_subtype := CASE new.payment_method
    WHEN 'cash' THEN 'cash'
    WHEN 'bank' THEN 'bank'
    WHEN 'mobile_money' THEN 'mobile_money'
  END;

  IF NOT EXISTS (
    SELECT 1 FROM public.chart_of_accounts a
    WHERE a.company_id=new.company_id
      AND a.id=new.payment_account_id
      AND a.account_type='asset'
      AND a.account_subtype=v_expected_subtype
      AND a.is_active AND a.is_postable
  ) THEN
    RAISE EXCEPTION 'Receipt payment account must be an active postable account matching the selected payment method'
      USING errcode='23514';
  END IF;

  RETURN new;
END;
$$;

REVOKE ALL ON FUNCTION private.validate_sales_receipt_links()
  FROM public,anon,authenticated;

CREATE TRIGGER sales_receipts_validate_links
BEFORE INSERT OR UPDATE OF company_id,customer_party_id,currency_code,payment_method,payment_account_id
ON public.sales_receipts
FOR EACH ROW EXECUTE FUNCTION private.validate_sales_receipt_links();

-- Private transaction context reserved for the controlled posting/cancellation RPCs
-- added in later Phase 8.5 steps. No client role can write this table.
CREATE TABLE private.sales_receipt_lifecycle_context (
  transaction_id bigint NOT NULL,
  company_id uuid NOT NULL,
  receipt_id uuid NOT NULL,
  actor_user_id uuid NOT NULL,
  target_status text NOT NULL CHECK (target_status IN ('posted','cancelled')),
  PRIMARY KEY(transaction_id,company_id,receipt_id)
);
REVOKE ALL ON private.sales_receipt_lifecycle_context FROM public,anon,authenticated;

CREATE OR REPLACE FUNCTION private.guard_sales_receipt_write()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_company_id uuid;
  v_receipt_id uuid;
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
      IF (to_jsonb(new)-'status'-'updated_at') IS DISTINCT FROM
         (to_jsonb(old)-'status'-'updated_at') THEN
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

CREATE TRIGGER sales_receipts_guard_write
BEFORE UPDATE OR DELETE ON public.sales_receipts
FOR EACH ROW EXECUTE FUNCTION private.guard_sales_receipt_write();

CREATE OR REPLACE FUNCTION private.record_sales_receipt_initial_status()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  INSERT INTO public.sales_receipt_status_history(
    company_id,receipt_id,from_status,to_status,changed_by
  ) VALUES(new.company_id,new.id,NULL,new.status,auth.uid());
  RETURN new;
END;
$$;

REVOKE ALL ON FUNCTION private.record_sales_receipt_initial_status()
  FROM public,anon,authenticated;

CREATE TRIGGER sales_receipts_record_initial_status
AFTER INSERT ON public.sales_receipts
FOR EACH ROW EXECUTE FUNCTION private.record_sales_receipt_initial_status();

CREATE OR REPLACE FUNCTION private.guard_sales_receipt_history_write()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  RAISE EXCEPTION 'Customer receipt status history is immutable'
    USING errcode='42501';
END;
$$;

REVOKE ALL ON FUNCTION private.guard_sales_receipt_history_write()
  FROM public,anon,authenticated;

CREATE TRIGGER sales_receipt_history_immutable
BEFORE UPDATE OR DELETE ON public.sales_receipt_status_history
FOR EACH ROW EXECUTE FUNCTION private.guard_sales_receipt_history_write();

ALTER TABLE public.sales_receipts ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.sales_receipt_status_history ENABLE ROW LEVEL SECURITY;

INSERT INTO public.permissions(code,module,description) VALUES
  ('sales_receipts.read','sales_receipts','View customer receipts and receipt history'),
  ('sales_receipts.manage','sales_receipts','Create and maintain draft customer receipts')
ON CONFLICT (code) DO NOTHING;

INSERT INTO public.role_permissions(role_id,permission_id)
SELECT r.id,p.id
FROM public.roles r
JOIN public.permissions p ON
  (p.code='sales_receipts.read' AND r.code IN
    ('owner','admin','accountant','project_manager','procurement_officer','site_supervisor','viewer'))
  OR
  (p.code='sales_receipts.manage' AND r.code IN ('owner','admin','accountant'))
ON CONFLICT DO NOTHING;

CREATE POLICY sales_receipts_read ON public.sales_receipts
FOR SELECT TO authenticated
USING ((SELECT private.has_company_permission(company_id,'sales_receipts.read')));

CREATE POLICY sales_receipts_insert_draft ON public.sales_receipts
FOR INSERT TO authenticated
WITH CHECK (
  status='draft'
  AND created_by=auth.uid()
  AND (SELECT private.has_company_permission(company_id,'sales_receipts.manage'))
);

CREATE POLICY sales_receipts_update_draft ON public.sales_receipts
FOR UPDATE TO authenticated
USING (
  status='draft'
  AND (SELECT private.has_company_permission(company_id,'sales_receipts.manage'))
)
WITH CHECK (
  status='draft'
  AND (SELECT private.has_company_permission(company_id,'sales_receipts.manage'))
);

CREATE POLICY sales_receipt_history_read ON public.sales_receipt_status_history
FOR SELECT TO authenticated
USING ((SELECT private.has_company_permission(company_id,'sales_receipts.read')));

REVOKE ALL ON public.sales_receipts,public.sales_receipt_status_history FROM anon,authenticated;
GRANT SELECT ON public.sales_receipts,public.sales_receipt_status_history TO authenticated;
GRANT INSERT (
  company_id,customer_party_id,receipt_date,currency_code,amount,
  payment_method,payment_account_id,external_reference,notes
) ON public.sales_receipts TO authenticated;
GRANT UPDATE (
  customer_party_id,receipt_date,currency_code,amount,payment_method,
  payment_account_id,external_reference,notes
) ON public.sales_receipts TO authenticated;

COMMENT ON TABLE public.sales_receipts IS
  'Customer cash, bank and mobile-money receipt records. Draft capture does not allocate invoices or post to the general ledger.';
COMMENT ON TABLE public.sales_receipt_status_history IS
  'Append-only customer receipt lifecycle history.';
