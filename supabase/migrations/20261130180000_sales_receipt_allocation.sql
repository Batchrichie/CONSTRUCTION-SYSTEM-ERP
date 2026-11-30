-- Phase 8.5 Step 3: controlled customer receipt allocation to issued invoices.
-- Allocation is a subledger application only: it creates no journal and recognises no revenue.

CREATE TABLE public.sales_receipt_allocations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE RESTRICT,
  receipt_id uuid NOT NULL,
  invoice_id uuid NOT NULL,
  amount numeric(20,4) NOT NULL CHECK (amount > 0 AND amount = round(amount,4)),
  idempotency_key text NOT NULL CHECK (length(btrim(idempotency_key)) BETWEEN 8 AND 120),
  request_hash text NOT NULL CHECK (length(request_hash)=32),
  allocated_by uuid NOT NULL REFERENCES auth.users(id) ON DELETE RESTRICT,
  allocated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE(company_id,id),
  UNIQUE(company_id,idempotency_key),
  FOREIGN KEY(company_id,receipt_id)
    REFERENCES public.sales_receipts(company_id,id) ON DELETE RESTRICT,
  FOREIGN KEY(company_id,invoice_id)
    REFERENCES public.sales_invoices(company_id,id) ON DELETE RESTRICT
);

CREATE INDEX sales_receipt_allocations_receipt_idx
  ON public.sales_receipt_allocations(company_id,receipt_id);
CREATE INDEX sales_receipt_allocations_invoice_idx
  ON public.sales_receipt_allocations(company_id,invoice_id);

ALTER TABLE public.sales_receipt_allocations ENABLE ROW LEVEL SECURITY;

INSERT INTO public.permissions(code,module,description) VALUES
  ('sales_receipts.allocate','sales_receipts','Allocate posted customer receipts to issued invoices')
ON CONFLICT (code) DO NOTHING;

INSERT INTO public.role_permissions(role_id,permission_id)
SELECT r.id,p.id
FROM public.roles r
JOIN public.permissions p ON p.code='sales_receipts.allocate'
WHERE r.code='accountant'
ON CONFLICT DO NOTHING;

CREATE POLICY sales_receipt_allocations_read ON public.sales_receipt_allocations
FOR SELECT TO authenticated
USING (
  (SELECT private.has_company_permission(company_id,'sales_receipts.read'))
  AND (SELECT private.has_company_permission(company_id,'sales_invoices.read'))
);

REVOKE ALL ON public.sales_receipt_allocations FROM anon,authenticated;
GRANT SELECT ON public.sales_receipt_allocations TO authenticated;

CREATE OR REPLACE FUNCTION private.guard_sales_receipt_allocation_immutable()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  RAISE EXCEPTION 'Customer receipt allocations are immutable'
    USING errcode='42501';
END;
$$;

REVOKE ALL ON FUNCTION private.guard_sales_receipt_allocation_immutable()
  FROM public,anon,authenticated;

CREATE TRIGGER sales_receipt_allocations_immutable
BEFORE UPDATE OR DELETE ON public.sales_receipt_allocations
FOR EACH ROW EXECUTE FUNCTION private.guard_sales_receipt_allocation_immutable();

CREATE OR REPLACE FUNCTION private.guard_sales_invoice_cancellation_with_allocations()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF new.status='cancelled' AND old.status IS DISTINCT FROM new.status
     AND EXISTS (
       SELECT 1 FROM public.sales_receipt_allocations a
       WHERE a.company_id=old.company_id AND a.invoice_id=old.id
     ) THEN
    RAISE EXCEPTION 'An invoice with allocated customer receipts cannot be cancelled until its allocations are resolved'
      USING errcode='23514';
  END IF;
  RETURN new;
END;
$$;

REVOKE ALL ON FUNCTION private.guard_sales_invoice_cancellation_with_allocations()
  FROM public,anon,authenticated;

CREATE TRIGGER sales_invoices_guard_allocated_cancellation
BEFORE UPDATE OF status ON public.sales_invoices
FOR EACH ROW EXECUTE FUNCTION private.guard_sales_invoice_cancellation_with_allocations();

CREATE OR REPLACE FUNCTION private.allocate_sales_receipt(
  p_company_id uuid,
  p_receipt_id uuid,
  p_invoice_id uuid,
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
  v_receipt public.sales_receipts%ROWTYPE;
  v_invoice public.sales_invoices%ROWTYPE;
  v_existing public.sales_receipt_allocations%ROWTYPE;
  v_invoice_total numeric(20,4);
  v_receipt_allocated numeric(20,4);
  v_invoice_allocated numeric(20,4);
  v_request_hash text;
  v_allocation_id uuid;
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Authentication is required' USING errcode='28000';
  END IF;
  IF NOT private.has_company_permission(p_company_id,'sales_receipts.allocate') THEN
    RAISE EXCEPTION 'You do not have permission to allocate customer receipts for this company'
      USING errcode='42501';
  END IF;
  IF p_amount IS NULL OR p_amount<=0 OR p_amount<>round(p_amount,4) THEN
    RAISE EXCEPTION 'Allocation amount must be positive and contain no more than four decimal places'
      USING errcode='22023';
  END IF;
  IF p_idempotency_key IS NULL OR length(btrim(p_idempotency_key))<8
     OR length(btrim(p_idempotency_key))>120 THEN
    RAISE EXCEPTION 'A unique allocation request key between 8 and 120 characters is required'
      USING errcode='22023';
  END IF;

  -- Serialize duplicate request keys even when a client accidentally retries
  -- with a different receipt row; then lock receipt followed by invoice.
  PERFORM pg_advisory_xact_lock(hashtextextended(p_company_id::text||':'||btrim(p_idempotency_key),0));

  -- Receipt lock serializes depletion; invoice lock serializes competing receipts.
  SELECT * INTO v_receipt
  FROM public.sales_receipts r
  WHERE r.company_id=p_company_id AND r.id=p_receipt_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Customer receipt not found for this company' USING errcode='P0002';
  END IF;

  v_request_hash := md5(jsonb_build_object(
    'company_id',p_company_id,'receipt_id',p_receipt_id,
    'invoice_id',p_invoice_id,'amount',p_amount
  )::text);

  SELECT * INTO v_existing
  FROM public.sales_receipt_allocations a
  WHERE a.company_id=p_company_id AND a.idempotency_key=btrim(p_idempotency_key);
  IF FOUND THEN
    IF v_existing.request_hash IS DISTINCT FROM v_request_hash THEN
      RAISE EXCEPTION 'Allocation request key was already used with a different payload'
        USING errcode='23505';
    END IF;
    RETURN v_existing.id;
  END IF;

  IF v_receipt.status<>'posted' THEN
    RAISE EXCEPTION 'Only posted customer receipts can be allocated' USING errcode='22023';
  END IF;

  SELECT * INTO v_invoice
  FROM public.sales_invoices i
  WHERE i.company_id=p_company_id AND i.id=p_invoice_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Customer invoice not found for this company' USING errcode='P0002';
  END IF;
  IF v_invoice.status<>'issued' THEN
    RAISE EXCEPTION 'Only issued customer invoices can receive allocations' USING errcode='22023';
  END IF;
  IF v_receipt.customer_party_id<>v_invoice.customer_party_id THEN
    RAISE EXCEPTION 'Receipt and invoice must belong to the same customer' USING errcode='23514';
  END IF;
  IF v_receipt.currency_code<>v_invoice.currency_code THEN
    RAISE EXCEPTION 'Receipt and invoice currencies must match' USING errcode='22023';
  END IF;

  SELECT (coalesce(sum(li.line_total),0)-v_invoice.discount_amount+v_invoice.tax_amount)::numeric(20,4)
  INTO v_invoice_total
  FROM public.sales_invoice_items li
  WHERE li.company_id=p_company_id AND li.invoice_id=p_invoice_id;

  IF v_invoice_total<=0 THEN
    RAISE EXCEPTION 'Issued invoice has no positive billable total' USING errcode='23514';
  END IF;

  SELECT coalesce(sum(a.amount),0)::numeric(20,4)
  INTO v_receipt_allocated
  FROM public.sales_receipt_allocations a
  WHERE a.company_id=p_company_id AND a.receipt_id=p_receipt_id;

  SELECT coalesce(sum(a.amount),0)::numeric(20,4)
  INTO v_invoice_allocated
  FROM public.sales_receipt_allocations a
  WHERE a.company_id=p_company_id AND a.invoice_id=p_invoice_id;

  IF p_amount > v_receipt.amount-v_receipt_allocated THEN
    RAISE EXCEPTION 'Allocation exceeds the receipt unallocated balance'
      USING errcode='23514';
  END IF;
  IF p_amount > v_invoice_total-v_invoice_allocated THEN
    RAISE EXCEPTION 'Allocation exceeds the invoice outstanding balance'
      USING errcode='23514';
  END IF;

  INSERT INTO public.sales_receipt_allocations(
    company_id,receipt_id,invoice_id,amount,idempotency_key,request_hash,allocated_by
  ) VALUES (
    p_company_id,p_receipt_id,p_invoice_id,p_amount,btrim(p_idempotency_key),
    v_request_hash,v_user_id
  ) RETURNING id INTO v_allocation_id;

  INSERT INTO public.audit_logs(
    company_id,actor_user_id,action,entity_table,entity_id,old_values,new_values
  ) VALUES (
    p_company_id,v_user_id,'sales_receipt.allocated',
    'sales_receipt_allocations',v_allocation_id::text,
    jsonb_build_object('receipt_id',p_receipt_id,'invoice_id',p_invoice_id),
    jsonb_build_object('receipt_id',p_receipt_id,'invoice_id',p_invoice_id,
      'amount',p_amount,'currency',v_receipt.currency_code,
      'receipt_unallocated_after',v_receipt.amount-v_receipt_allocated-p_amount,
      'invoice_outstanding_after',v_invoice_total-v_invoice_allocated-p_amount)
  );

  RETURN v_allocation_id;
END;
$$;

REVOKE ALL ON FUNCTION private.allocate_sales_receipt(uuid,uuid,uuid,numeric,text)
  FROM public,anon,authenticated;
GRANT EXECUTE ON FUNCTION private.allocate_sales_receipt(uuid,uuid,uuid,numeric,text)
  TO authenticated;

CREATE OR REPLACE FUNCTION public.allocate_sales_receipt(
  p_company_id uuid,
  p_receipt_id uuid,
  p_invoice_id uuid,
  p_amount numeric,
  p_idempotency_key text
)
RETURNS uuid
LANGUAGE sql
SECURITY INVOKER
SET search_path = ''
AS $$
  SELECT private.allocate_sales_receipt(
    p_company_id,p_receipt_id,p_invoice_id,p_amount,p_idempotency_key
  );
$$;

REVOKE ALL ON FUNCTION public.allocate_sales_receipt(uuid,uuid,uuid,numeric,text)
  FROM public,anon;
GRANT EXECUTE ON FUNCTION public.allocate_sales_receipt(uuid,uuid,uuid,numeric,text)
  TO authenticated;

CREATE VIEW public.sales_invoice_balances
WITH (security_invoker=true)
AS
SELECT
  i.company_id,i.id AS invoice_id,i.invoice_number,i.customer_party_id,
  i.invoice_date,i.due_date,i.currency_code,i.status,
  (coalesce(t.subtotal,0)-i.discount_amount+i.tax_amount)::numeric(20,4) AS invoice_total,
  coalesce(a.allocated_amount,0)::numeric(20,4) AS allocated_amount,
  ((coalesce(t.subtotal,0)-i.discount_amount+i.tax_amount)-coalesce(a.allocated_amount,0))::numeric(20,4)
    AS outstanding_amount
FROM public.sales_invoices i
LEFT JOIN (
  SELECT li.company_id,li.invoice_id,sum(li.line_total)::numeric(20,4) AS subtotal
  FROM public.sales_invoice_items li GROUP BY li.company_id,li.invoice_id
) t ON t.company_id=i.company_id AND t.invoice_id=i.id
LEFT JOIN (
  SELECT sa.company_id,sa.invoice_id,sum(sa.amount)::numeric(20,4) AS allocated_amount
  FROM public.sales_receipt_allocations sa GROUP BY sa.company_id,sa.invoice_id
) a ON a.company_id=i.company_id AND a.invoice_id=i.id;

CREATE VIEW public.sales_receipt_balances
WITH (security_invoker=true)
AS
SELECT
  r.company_id,r.id AS receipt_id,r.receipt_number,r.customer_party_id,
  r.receipt_date,r.currency_code,r.amount,r.status,
  coalesce(a.allocated_amount,0)::numeric(20,4) AS allocated_amount,
  (r.amount-coalesce(a.allocated_amount,0))::numeric(20,4) AS unallocated_amount
FROM public.sales_receipts r
LEFT JOIN (
  SELECT sa.company_id,sa.receipt_id,sum(sa.amount)::numeric(20,4) AS allocated_amount
  FROM public.sales_receipt_allocations sa GROUP BY sa.company_id,sa.receipt_id
) a ON a.company_id=r.company_id AND a.receipt_id=r.id;

REVOKE ALL ON public.sales_invoice_balances,public.sales_receipt_balances FROM anon,authenticated;
GRANT SELECT ON public.sales_invoice_balances,public.sales_receipt_balances TO authenticated;

COMMENT ON TABLE public.sales_receipt_allocations IS
  'Immutable applications of posted customer receipts to issued invoices. Allocation is subledger-only and never creates a journal entry.';
COMMENT ON FUNCTION public.allocate_sales_receipt(uuid,uuid,uuid,numeric,text) IS
  'Applies part of a posted receipt to an issued invoice for the same customer and currency. Row locks, balances and idempotency prevent duplicate or excessive allocation; overpayments remain unapplied.';
