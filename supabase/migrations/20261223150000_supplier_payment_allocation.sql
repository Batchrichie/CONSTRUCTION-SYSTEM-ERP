-- Phase 9.4: immutable supplier payment-to-bill allocation.
-- Allocation is a payable subledger operation; it never creates another GL journal.

CREATE TABLE public.supplier_payment_allocations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE RESTRICT,
  payment_id uuid NOT NULL,
  bill_id uuid NOT NULL,
  amount numeric(20,4) NOT NULL CHECK (
    amount > 0 AND amount = round(amount,4)
    AND amount <= 9999999999999999.9999
  ),
  idempotency_key text NOT NULL CHECK (length(btrim(idempotency_key)) BETWEEN 8 AND 120),
  request_hash text NOT NULL CHECK (request_hash ~ '^[0-9a-f]{32}$'),
  allocated_by uuid NOT NULL REFERENCES auth.users(id) ON DELETE RESTRICT,
  allocated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (company_id,id),
  UNIQUE (company_id,idempotency_key),
  FOREIGN KEY (company_id,payment_id)
    REFERENCES public.supplier_payments(company_id,id) ON DELETE RESTRICT,
  FOREIGN KEY (company_id,bill_id)
    REFERENCES public.supplier_bills(company_id,id) ON DELETE RESTRICT
);

CREATE INDEX supplier_payment_allocations_payment_idx
  ON public.supplier_payment_allocations(company_id,payment_id,allocated_at);
CREATE INDEX supplier_payment_allocations_bill_idx
  ON public.supplier_payment_allocations(company_id,bill_id,allocated_at);

ALTER TABLE public.supplier_payment_allocations ENABLE ROW LEVEL SECURITY;

INSERT INTO public.permissions(code,module,description) VALUES
  ('supplier_payments.allocate','supplier_payments','Allocate posted supplier payments to posted supplier bills')
ON CONFLICT (code) DO NOTHING;

INSERT INTO public.role_permissions(role_id,permission_id)
SELECT r.id,p.id
FROM public.roles r
JOIN public.permissions p ON p.code='supplier_payments.allocate'
WHERE r.code='accountant'
ON CONFLICT DO NOTHING;

CREATE POLICY supplier_payment_allocations_read
ON public.supplier_payment_allocations
FOR SELECT TO authenticated
USING (
  (SELECT private.has_company_permission(company_id,'supplier_payments.read'))
  AND (SELECT private.has_company_permission(company_id,'supplier_bills.read'))
);

REVOKE ALL ON public.supplier_payment_allocations FROM anon,authenticated;
GRANT SELECT ON public.supplier_payment_allocations TO authenticated;

CREATE OR REPLACE FUNCTION private.guard_supplier_payment_allocation_immutable()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  RAISE EXCEPTION 'Supplier payment allocations are immutable'
    USING errcode='42501';
END;
$$;
REVOKE ALL ON FUNCTION private.guard_supplier_payment_allocation_immutable()
  FROM PUBLIC,anon,authenticated;

CREATE TRIGGER supplier_payment_allocations_immutable
BEFORE UPDATE OR DELETE ON public.supplier_payment_allocations
FOR EACH ROW EXECUTE FUNCTION private.guard_supplier_payment_allocation_immutable();

CREATE OR REPLACE FUNCTION private.allocate_supplier_payment(
  p_company_id uuid,
  p_payment_id uuid,
  p_bill_id uuid,
  p_amount numeric,
  p_idempotency_key text
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_payment public.supplier_payments%ROWTYPE;
  v_bill public.supplier_bills%ROWTYPE;
  v_existing public.supplier_payment_allocations%ROWTYPE;
  v_payment_allocated numeric(20,4);
  v_bill_allocated numeric(20,4);
  v_bill_total numeric(20,4);
  v_request_hash text;
  v_allocation_id uuid;
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Authentication is required' USING errcode='28000';
  END IF;
  IF NOT private.has_company_permission(p_company_id,'supplier_payments.allocate')
     OR NOT private.has_company_permission(p_company_id,'supplier_payments.read')
     OR NOT private.has_company_permission(p_company_id,'supplier_bills.read') THEN
    RAISE EXCEPTION 'You do not have permission to allocate supplier payments for this company'
      USING errcode='42501';
  END IF;
  IF p_amount IS NULL OR p_amount<=0 OR p_amount<>round(p_amount,4)
     OR p_amount>9999999999999999.9999 THEN
    RAISE EXCEPTION 'Allocation amount must be positive, within the supported limit and contain no more than four decimal places'
      USING errcode='22023';
  END IF;
  IF p_idempotency_key IS NULL OR length(btrim(p_idempotency_key))<8
     OR length(btrim(p_idempotency_key))>120 THEN
    RAISE EXCEPTION 'A unique allocation request key between 8 and 120 characters is required'
      USING errcode='22023';
  END IF;

  -- Serialize a request key before taking source-row locks. All requests lock
  -- payment first and bill second, preventing duplicate requests and races.
  PERFORM pg_advisory_xact_lock(
    hashtextextended(p_company_id::text||':'||btrim(p_idempotency_key),0)
  );

  v_request_hash := md5(jsonb_build_object(
    'company_id',p_company_id,'payment_id',p_payment_id,
    'bill_id',p_bill_id,'amount',p_amount
  )::text);

  SELECT * INTO v_existing
  FROM public.supplier_payment_allocations a
  WHERE a.company_id=p_company_id
    AND a.idempotency_key=btrim(p_idempotency_key);
  IF FOUND THEN
    IF v_existing.request_hash IS DISTINCT FROM v_request_hash THEN
      RAISE EXCEPTION 'Allocation request key was already used with a different payload'
        USING errcode='23505';
    END IF;
    RETURN v_existing.id;
  END IF;

  SELECT * INTO v_payment
  FROM public.supplier_payments p
  WHERE p.company_id=p_company_id AND p.id=p_payment_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Supplier payment not found for this company' USING errcode='P0002';
  END IF;
  IF v_payment.status<>'posted' THEN
    RAISE EXCEPTION 'Only posted supplier payments can be allocated' USING errcode='22023';
  END IF;

  SELECT * INTO v_bill
  FROM public.supplier_bills b
  WHERE b.company_id=p_company_id AND b.id=p_bill_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Supplier bill not found for this company' USING errcode='P0002';
  END IF;
  IF v_bill.status<>'posted' THEN
    RAISE EXCEPTION 'Only posted supplier bills can receive payment allocations' USING errcode='22023';
  END IF;
  IF v_payment.supplier_party_id<>v_bill.supplier_party_id THEN
    RAISE EXCEPTION 'Supplier payment and bill must belong to the same supplier'
      USING errcode='23514';
  END IF;
  IF v_payment.currency_code<>v_bill.currency_code THEN
    RAISE EXCEPTION 'Supplier payment and bill currencies must match'
      USING errcode='22023';
  END IF;

  SELECT t.total_amount::numeric(20,4)
  INTO v_bill_total
  FROM public.supplier_bill_totals t
  WHERE t.company_id=p_company_id AND t.bill_id=p_bill_id;
  IF v_bill_total IS NULL OR v_bill_total<=0 THEN
    RAISE EXCEPTION 'Posted supplier bill has no positive payable total'
      USING errcode='23514';
  END IF;

  SELECT coalesce(sum(a.amount),0)::numeric(20,4)
  INTO v_payment_allocated
  FROM public.supplier_payment_allocations a
  WHERE a.company_id=p_company_id AND a.payment_id=p_payment_id;

  SELECT coalesce(sum(a.amount),0)::numeric(20,4)
  INTO v_bill_allocated
  FROM public.supplier_payment_allocations a
  WHERE a.company_id=p_company_id AND a.bill_id=p_bill_id;

  IF p_amount>v_payment.amount-v_payment_allocated THEN
    RAISE EXCEPTION 'Allocation exceeds the supplier payment unallocated balance'
      USING errcode='23514';
  END IF;
  IF p_amount>v_bill_total-v_bill_allocated THEN
    RAISE EXCEPTION 'Allocation exceeds the supplier bill outstanding balance'
      USING errcode='23514';
  END IF;

  INSERT INTO public.supplier_payment_allocations(
    company_id,payment_id,bill_id,amount,idempotency_key,request_hash,allocated_by
  ) VALUES (
    p_company_id,p_payment_id,p_bill_id,p_amount,btrim(p_idempotency_key),
    v_request_hash,v_user_id
  ) RETURNING id INTO v_allocation_id;

  INSERT INTO public.audit_logs(
    company_id,actor_user_id,action,entity_table,entity_id,old_values,new_values
  ) VALUES (
    p_company_id,v_user_id,'supplier_payment.allocated',
    'supplier_payment_allocations',v_allocation_id::text,
    jsonb_build_object('payment_id',p_payment_id,'bill_id',p_bill_id),
    jsonb_build_object(
      'payment_id',p_payment_id,'bill_id',p_bill_id,'amount',p_amount,
      'currency',v_payment.currency_code,
      'payment_unallocated_after',v_payment.amount-v_payment_allocated-p_amount,
      'bill_outstanding_after',v_bill_total-v_bill_allocated-p_amount
    )
  );

  RETURN v_allocation_id;
END;
$$;

REVOKE ALL ON FUNCTION private.allocate_supplier_payment(uuid,uuid,uuid,numeric,text)
  FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION private.allocate_supplier_payment(uuid,uuid,uuid,numeric,text)
  TO authenticated;

CREATE OR REPLACE FUNCTION public.allocate_supplier_payment(
  p_company_id uuid,
  p_payment_id uuid,
  p_bill_id uuid,
  p_amount numeric,
  p_idempotency_key text
)
RETURNS uuid
LANGUAGE sql
SECURITY INVOKER
SET search_path = ''
AS $$
  SELECT private.allocate_supplier_payment(
    p_company_id,p_payment_id,p_bill_id,p_amount,p_idempotency_key
  );
$$;
REVOKE ALL ON FUNCTION public.allocate_supplier_payment(uuid,uuid,uuid,numeric,text)
  FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.allocate_supplier_payment(uuid,uuid,uuid,numeric,text)
  TO authenticated;

CREATE VIEW public.supplier_bill_balances
WITH (security_invoker=true)
AS
SELECT
  b.company_id,b.id AS bill_id,b.bill_number,b.supplier_party_id,
  b.supplier_invoice_reference,b.bill_date,b.due_date,b.currency_code,b.status,
  t.subtotal,t.discount_amount,t.tax_amount,t.total_amount,
  coalesce(a.allocated_amount,0)::numeric(20,4) AS allocated_amount,
  (t.total_amount-coalesce(a.allocated_amount,0))::numeric(20,4) AS outstanding_amount,
  CASE
    WHEN b.status<>'posted' THEN 'not_payable'
    WHEN coalesce(a.allocated_amount,0)=0 THEN 'unpaid'
    WHEN t.total_amount-coalesce(a.allocated_amount,0)=0 THEN 'paid'
    ELSE 'partially_paid'
  END AS settlement_status
FROM public.supplier_bills b
JOIN public.supplier_bill_totals t
  ON t.company_id=b.company_id AND t.bill_id=b.id
LEFT JOIN (
  SELECT x.company_id,x.bill_id,sum(x.amount)::numeric(20,4) AS allocated_amount
  FROM public.supplier_payment_allocations x
  GROUP BY x.company_id,x.bill_id
) a ON a.company_id=b.company_id AND a.bill_id=b.id;

CREATE VIEW public.supplier_payment_balances
WITH (security_invoker=true)
AS
SELECT
  p.company_id,p.id AS payment_id,p.payment_number,p.supplier_party_id,
  p.payment_date,p.currency_code,p.amount,p.status,
  coalesce(a.allocated_amount,0)::numeric(20,4) AS allocated_amount,
  (p.amount-coalesce(a.allocated_amount,0))::numeric(20,4) AS unallocated_amount
FROM public.supplier_payments p
LEFT JOIN (
  SELECT x.company_id,x.payment_id,sum(x.amount)::numeric(20,4) AS allocated_amount
  FROM public.supplier_payment_allocations x
  GROUP BY x.company_id,x.payment_id
) a ON a.company_id=p.company_id AND a.payment_id=p.id;

REVOKE ALL ON public.supplier_bill_balances,public.supplier_payment_balances
  FROM anon,authenticated;
GRANT SELECT ON public.supplier_bill_balances,public.supplier_payment_balances
  TO authenticated;

COMMENT ON TABLE public.supplier_payment_allocations IS
  'Immutable company-scoped allocations of posted supplier payments to posted supplier bills. Allocation is subledger-only and never creates a second journal entry.';
COMMENT ON FUNCTION public.allocate_supplier_payment(uuid,uuid,uuid,numeric,text) IS
  'Allocates part of a posted supplier payment to a posted bill for the same supplier and currency. Row locks and idempotency protect payment and bill balances; unapplied payments remain supplier credits.';
