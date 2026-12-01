-- Phase 8.6 Step 1: customer credit-note draft foundation.
-- Credit notes are linked to issued invoices, but remain non-posting until the
-- controlled credit-note issue workflow is delivered in a later step.

CREATE TABLE public.sales_credit_notes (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE RESTRICT,
  credit_note_number text NOT NULL CHECK (length(btrim(credit_note_number)) BETWEEN 1 AND 40),
  invoice_id uuid NOT NULL,
  customer_party_id uuid NOT NULL,
  credit_note_date date NOT NULL DEFAULT current_date,
  currency_code char(3) NOT NULL DEFAULT 'GHS',
  reason text NOT NULL CHECK (length(btrim(reason)) BETWEEN 3 AND 500),
  discount_amount numeric(20,4) NOT NULL DEFAULT 0
    CHECK (discount_amount >= 0 AND discount_amount = round(discount_amount,4)),
  tax_amount numeric(20,4) NOT NULL DEFAULT 0
    CHECK (tax_amount >= 0 AND tax_amount = round(tax_amount,4)),
  status text NOT NULL DEFAULT 'draft'
    CHECK (status IN ('draft','issued','cancelled')),
  notes text,
  created_by uuid NOT NULL DEFAULT auth.uid() REFERENCES auth.users(id) ON DELETE RESTRICT,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE(company_id,id),
  UNIQUE(company_id,credit_note_number),
  FOREIGN KEY(company_id,invoice_id)
    REFERENCES public.sales_invoices(company_id,id) ON DELETE RESTRICT,
  FOREIGN KEY(company_id,customer_party_id)
    REFERENCES public.business_parties(company_id,id) ON DELETE RESTRICT,
  CHECK (discount_amount <= 9999999999999999.9999),
  CHECK (tax_amount <= 9999999999999999.9999)
);

CREATE TABLE public.sales_credit_note_items (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE RESTRICT,
  credit_note_id uuid NOT NULL,
  line_number integer NOT NULL CHECK (line_number > 0),
  description text NOT NULL CHECK (length(btrim(description)) BETWEEN 1 AND 500),
  unit text NOT NULL DEFAULT 'item' CHECK (length(btrim(unit)) BETWEEN 1 AND 30),
  quantity numeric(20,4) NOT NULL CHECK (quantity > 0 AND quantity = round(quantity,4)),
  unit_rate numeric(20,4) NOT NULL CHECK (unit_rate >= 0 AND unit_rate = round(unit_rate,4)),
  line_total numeric(20,4) GENERATED ALWAYS AS (round(quantity * unit_rate,4)) STORED,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE(company_id,id),
  UNIQUE(company_id,credit_note_id,line_number),
  FOREIGN KEY(company_id,credit_note_id)
    REFERENCES public.sales_credit_notes(company_id,id) ON DELETE RESTRICT
);

CREATE TABLE public.sales_credit_note_status_history (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE RESTRICT,
  credit_note_id uuid NOT NULL,
  from_status text,
  to_status text NOT NULL CHECK (to_status IN ('draft','issued','cancelled')),
  note text,
  changed_by uuid REFERENCES auth.users(id) ON DELETE RESTRICT,
  changed_at timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY(company_id,credit_note_id)
    REFERENCES public.sales_credit_notes(company_id,id) ON DELETE RESTRICT
);

INSERT INTO private.company_reference_sequences(company_id,sequence_key,next_value)
SELECT company_id,'sales_credit_notes',
       coalesce(max((regexp_match(credit_note_number,'^CN-([0-9]+)$'))[1]::bigint),0)+1
FROM public.sales_credit_notes
GROUP BY company_id
ON CONFLICT(company_id,sequence_key)
DO UPDATE SET next_value = greatest(
  private.company_reference_sequences.next_value,excluded.next_value
);

CREATE TRIGGER sales_credit_notes_assign_reference
BEFORE INSERT ON public.sales_credit_notes
FOR EACH ROW EXECUTE FUNCTION private.assign_company_reference('credit_note_number','CN');

CREATE OR REPLACE FUNCTION private.validate_sales_credit_note_links()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_invoice public.sales_invoices%ROWTYPE;
BEGIN
  SELECT * INTO v_invoice
  FROM public.sales_invoices i
  WHERE i.company_id=new.company_id AND i.id=new.invoice_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Original customer invoice was not found in this company'
      USING errcode='P0002';
  END IF;
  IF v_invoice.status<>'issued' THEN
    RAISE EXCEPTION 'A credit note must reference an issued customer invoice'
      USING errcode='23514';
  END IF;
  IF new.customer_party_id IS DISTINCT FROM v_invoice.customer_party_id THEN
    RAISE EXCEPTION 'Credit note customer must match the original invoice customer'
      USING errcode='23514';
  END IF;
  IF new.currency_code IS DISTINCT FROM v_invoice.currency_code THEN
    RAISE EXCEPTION 'Credit note currency must match the original invoice currency'
      USING errcode='23514';
  END IF;
  RETURN new;
END;
$$;

REVOKE ALL ON FUNCTION private.validate_sales_credit_note_links()
  FROM public,anon,authenticated;

CREATE TRIGGER sales_credit_notes_validate_links
BEFORE INSERT OR UPDATE OF company_id,invoice_id,customer_party_id,currency_code
ON public.sales_credit_notes
FOR EACH ROW EXECUTE FUNCTION private.validate_sales_credit_note_links();

CREATE OR REPLACE FUNCTION private.guard_sales_credit_note_item_write()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_company_id uuid;
  v_credit_note_id uuid;
BEGIN
  v_company_id := CASE WHEN tg_op='DELETE' THEN old.company_id ELSE new.company_id END;
  v_credit_note_id := CASE WHEN tg_op='DELETE' THEN old.credit_note_id ELSE new.credit_note_id END;
  IF NOT EXISTS (
    SELECT 1 FROM public.sales_credit_notes cn
    WHERE cn.company_id=v_company_id AND cn.id=v_credit_note_id AND cn.status='draft'
  ) THEN
    RAISE EXCEPTION 'Credit note lines can only be changed while the credit note is a draft'
      USING errcode='23514';
  END IF;
  IF tg_op='DELETE' THEN RETURN old; END IF;
  RETURN new;
END;
$$;

REVOKE ALL ON FUNCTION private.guard_sales_credit_note_item_write()
  FROM public,anon,authenticated;

CREATE TRIGGER sales_credit_note_items_draft_only
BEFORE INSERT OR UPDATE OR DELETE ON public.sales_credit_note_items
FOR EACH ROW EXECUTE FUNCTION private.guard_sales_credit_note_item_write();

CREATE OR REPLACE FUNCTION private.record_sales_credit_note_initial_status()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  INSERT INTO public.sales_credit_note_status_history(
    company_id,credit_note_id,from_status,to_status,changed_by
  ) VALUES(new.company_id,new.id,NULL,new.status,auth.uid());
  RETURN new;
END;
$$;

REVOKE ALL ON FUNCTION private.record_sales_credit_note_initial_status()
  FROM public,anon,authenticated;

CREATE TRIGGER sales_credit_notes_record_initial_status
AFTER INSERT ON public.sales_credit_notes
FOR EACH ROW EXECUTE FUNCTION private.record_sales_credit_note_initial_status();

CREATE OR REPLACE FUNCTION private.record_sales_credit_note_status_update()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF new.status IS DISTINCT FROM old.status THEN
    INSERT INTO public.sales_credit_note_status_history(
      company_id,credit_note_id,from_status,to_status,note,changed_by
    ) VALUES(new.company_id,new.id,old.status,new.status,
      CASE new.status
        WHEN 'issued' THEN 'Credit note issued'
        WHEN 'cancelled' THEN coalesce(nullif(btrim(new.reason),''),'Credit note cancelled')
        ELSE NULL
      END,auth.uid());
  END IF;
  RETURN new;
END;
$$;

REVOKE ALL ON FUNCTION private.record_sales_credit_note_status_update()
  FROM public,anon,authenticated;

CREATE TRIGGER sales_credit_notes_record_status_transition
AFTER UPDATE OF status ON public.sales_credit_notes
FOR EACH ROW WHEN(old.status IS DISTINCT FROM new.status)
EXECUTE FUNCTION private.record_sales_credit_note_status_update();

CREATE VIEW public.sales_credit_note_totals
WITH(security_invoker=true)
AS
SELECT cn.company_id,cn.id AS credit_note_id,cn.credit_note_number,
  cn.invoice_id,cn.customer_party_id,cn.credit_note_date,cn.currency_code,
  cn.reason,cn.status,coalesce(sum(li.line_total),0)::numeric(20,4) AS subtotal,
  cn.discount_amount,cn.tax_amount,
  (coalesce(sum(li.line_total),0)-cn.discount_amount+cn.tax_amount)::numeric(20,4) AS total_amount
FROM public.sales_credit_notes cn
LEFT JOIN public.sales_credit_note_items li
  ON li.company_id=cn.company_id AND li.credit_note_id=cn.id
GROUP BY cn.company_id,cn.id;

ALTER TABLE public.sales_credit_notes ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.sales_credit_note_items ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.sales_credit_note_status_history ENABLE ROW LEVEL SECURITY;

INSERT INTO public.permissions(code,module,description) VALUES
 ('sales_credit_notes.read','sales_credit_notes','View customer credit notes and history'),
 ('sales_credit_notes.manage','sales_credit_notes','Create and maintain draft customer credit notes')
ON CONFLICT(code) DO NOTHING;

INSERT INTO public.role_permissions(role_id,permission_id)
SELECT r.id,p.id
FROM public.roles r
JOIN public.permissions p ON
  (p.code='sales_credit_notes.read' AND r.code IN ('owner','admin','accountant','project_manager','procurement_officer','site_supervisor','viewer'))
  OR
  (p.code='sales_credit_notes.manage' AND r.code IN ('owner','admin','accountant'))
ON CONFLICT DO NOTHING;

CREATE POLICY sales_credit_notes_read ON public.sales_credit_notes
FOR SELECT TO authenticated
USING((SELECT private.has_company_permission(company_id,'sales_credit_notes.read')));
CREATE POLICY sales_credit_notes_insert_draft ON public.sales_credit_notes
FOR INSERT TO authenticated
WITH CHECK(status='draft' AND created_by=auth.uid()
  AND (SELECT private.has_company_permission(company_id,'sales_credit_notes.manage')));
CREATE POLICY sales_credit_notes_update_draft ON public.sales_credit_notes
FOR UPDATE TO authenticated
USING(status='draft' AND (SELECT private.has_company_permission(company_id,'sales_credit_notes.manage')))
WITH CHECK(status='draft' AND (SELECT private.has_company_permission(company_id,'sales_credit_notes.manage')));

CREATE POLICY sales_credit_note_items_read ON public.sales_credit_note_items
FOR SELECT TO authenticated
USING((SELECT private.has_company_permission(company_id,'sales_credit_notes.read')));
CREATE POLICY sales_credit_note_items_insert_draft ON public.sales_credit_note_items
FOR INSERT TO authenticated
WITH CHECK((SELECT private.has_company_permission(company_id,'sales_credit_notes.manage'))
  AND EXISTS(SELECT 1 FROM public.sales_credit_notes cn
    WHERE cn.company_id=sales_credit_note_items.company_id
      AND cn.id=sales_credit_note_items.credit_note_id AND cn.status='draft'));
CREATE POLICY sales_credit_note_items_update_draft ON public.sales_credit_note_items
FOR UPDATE TO authenticated
USING((SELECT private.has_company_permission(company_id,'sales_credit_notes.manage'))
  AND EXISTS(SELECT 1 FROM public.sales_credit_notes cn
    WHERE cn.company_id=sales_credit_note_items.company_id
      AND cn.id=sales_credit_note_items.credit_note_id AND cn.status='draft'))
WITH CHECK((SELECT private.has_company_permission(company_id,'sales_credit_notes.manage'))
  AND EXISTS(SELECT 1 FROM public.sales_credit_notes cn
    WHERE cn.company_id=sales_credit_note_items.company_id
      AND cn.id=sales_credit_note_items.credit_note_id AND cn.status='draft'));
CREATE POLICY sales_credit_note_items_delete_draft ON public.sales_credit_note_items
FOR DELETE TO authenticated
USING((SELECT private.has_company_permission(company_id,'sales_credit_notes.manage'))
  AND EXISTS(SELECT 1 FROM public.sales_credit_notes cn
    WHERE cn.company_id=sales_credit_note_items.company_id
      AND cn.id=sales_credit_note_items.credit_note_id AND cn.status='draft'));

CREATE POLICY sales_credit_note_history_read ON public.sales_credit_note_status_history
FOR SELECT TO authenticated
USING((SELECT private.has_company_permission(company_id,'sales_credit_notes.read')));

REVOKE ALL ON public.sales_credit_notes,public.sales_credit_note_items,
  public.sales_credit_note_status_history FROM anon,authenticated;
GRANT SELECT,INSERT,UPDATE ON public.sales_credit_notes TO authenticated;
GRANT SELECT,INSERT,UPDATE,DELETE ON public.sales_credit_note_items TO authenticated;
GRANT SELECT ON public.sales_credit_note_status_history,public.sales_credit_note_totals TO authenticated;

COMMENT ON TABLE public.sales_credit_notes IS
 'Draft customer credit notes linked to an issued original invoice. Draft foundation only; no journal posting occurs here.';
COMMENT ON FUNCTION private.validate_sales_credit_note_links() IS
 'Ensures each credit note references an issued invoice for the same company, customer and currency.';
