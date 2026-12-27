-- Phase 10.1: purchase requisition draft and approval foundation.
-- Requisitions are commitments only: this migration creates no supplier order,
-- inventory movement, supplier bill, payable or general-ledger journal.

CREATE TABLE public.purchase_requisitions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE RESTRICT,
  requisition_number text NOT NULL CHECK (length(btrim(requisition_number)) BETWEEN 1 AND 40),
  project_id uuid NOT NULL,
  requested_by uuid NOT NULL DEFAULT auth.uid() REFERENCES auth.users(id) ON DELETE RESTRICT,
  needed_by date,
  priority text NOT NULL DEFAULT 'normal' CHECK (priority IN ('low','normal','high','urgent')),
  purpose text NOT NULL CHECK (length(btrim(purpose)) BETWEEN 3 AND 1000),
  status text NOT NULL DEFAULT 'draft'
    CHECK (status IN ('draft','submitted','approved','rejected','cancelled')),
  submitted_by uuid REFERENCES auth.users(id) ON DELETE RESTRICT,
  submitted_at timestamptz,
  decided_by uuid REFERENCES auth.users(id) ON DELETE RESTRICT,
  decided_at timestamptz,
  decision_note text CHECK (decision_note IS NULL OR length(decision_note) <= 1000),
  created_by uuid NOT NULL DEFAULT auth.uid() REFERENCES auth.users(id) ON DELETE RESTRICT,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (company_id,id),
  UNIQUE (company_id,requisition_number),
  FOREIGN KEY (company_id,project_id)
    REFERENCES public.projects(company_id,id) ON DELETE RESTRICT,
  CHECK (
    (status IN ('submitted','approved','rejected') AND submitted_by IS NOT NULL AND submitted_at IS NOT NULL)
    OR status IN ('draft','cancelled')
  ),
  CHECK (
    (status IN ('approved','rejected') AND decided_by IS NOT NULL AND decided_at IS NOT NULL)
    OR status NOT IN ('approved','rejected')
  ),
  CHECK (status <> 'rejected' OR nullif(btrim(decision_note),'') IS NOT NULL),
  CHECK (status <> 'approved' OR decided_by IS DISTINCT FROM requested_by)
);

CREATE INDEX purchase_requisitions_company_project_date_idx
  ON public.purchase_requisitions(company_id,project_id,created_at DESC);
CREATE INDEX purchase_requisitions_company_status_date_idx
  ON public.purchase_requisitions(company_id,status,created_at DESC);

CREATE TABLE public.purchase_requisition_items (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE RESTRICT,
  requisition_id uuid NOT NULL,
  line_number integer NOT NULL CHECK (line_number > 0),
  description text NOT NULL CHECK (length(btrim(description)) BETWEEN 1 AND 500),
  unit text NOT NULL DEFAULT 'item' CHECK (length(btrim(unit)) BETWEEN 1 AND 30),
  quantity numeric NOT NULL
    CHECK (quantity > 0 AND quantity = round(quantity,4) AND quantity <= 9999999999999999.9999),
  estimated_unit_cost numeric NOT NULL DEFAULT 0
    CHECK (estimated_unit_cost >= 0 AND estimated_unit_cost = round(estimated_unit_cost,4) AND estimated_unit_cost <= 9999999999999999.9999),
  estimated_line_total numeric(20,4)
    GENERATED ALWAYS AS (round(quantity * estimated_unit_cost,4)) STORED,
  cost_code_id uuid,
  notes text CHECK (notes IS NULL OR length(notes) <= 500),
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (company_id,id),
  UNIQUE (company_id,requisition_id,line_number),
  FOREIGN KEY (company_id,requisition_id)
    REFERENCES public.purchase_requisitions(company_id,id) ON DELETE RESTRICT,
  FOREIGN KEY (company_id,cost_code_id)
    REFERENCES public.cost_codes(company_id,id) ON DELETE RESTRICT
);

CREATE INDEX purchase_requisition_items_company_request_idx
  ON public.purchase_requisition_items(company_id,requisition_id,line_number);

CREATE TABLE public.purchase_requisition_status_history (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE RESTRICT,
  requisition_id uuid NOT NULL,
  from_status text CHECK (from_status IS NULL OR from_status IN ('draft','submitted','approved','rejected','cancelled')),
  to_status text NOT NULL CHECK (to_status IN ('draft','submitted','approved','rejected','cancelled')),
  note text,
  changed_by uuid REFERENCES auth.users(id) ON DELETE RESTRICT,
  changed_at timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (company_id,requisition_id)
    REFERENCES public.purchase_requisitions(company_id,id) ON DELETE RESTRICT
);

CREATE INDEX purchase_requisition_history_request_idx
  ON public.purchase_requisition_status_history(company_id,requisition_id,changed_at DESC);

CREATE TRIGGER purchase_requisitions_assign_reference
BEFORE INSERT ON public.purchase_requisitions
FOR EACH ROW EXECUTE FUNCTION private.assign_company_reference('requisition_number','PRQ');

CREATE TRIGGER purchase_requisitions_touch_updated_at
BEFORE UPDATE ON public.purchase_requisitions
FOR EACH ROW EXECUTE FUNCTION private.touch_commercial_updated_at();

CREATE OR REPLACE FUNCTION private.validate_purchase_requisition_links()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NEW.needed_by IS NOT NULL AND NEW.needed_by < current_date THEN
    RAISE EXCEPTION 'Required-by date cannot be in the past' USING errcode='23514';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.projects p
    WHERE p.company_id=NEW.company_id AND p.id=NEW.project_id
      AND p.status NOT IN ('cancelled','completed')
  ) THEN
    RAISE EXCEPTION 'Purchase requisition project must be active and belong to this company'
      USING errcode='23514';
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION private.validate_purchase_requisition_links() FROM PUBLIC,anon,authenticated;

CREATE TRIGGER purchase_requisitions_validate_project
BEFORE INSERT OR UPDATE OF company_id,project_id,needed_by ON public.purchase_requisitions
FOR EACH ROW EXECUTE FUNCTION private.validate_purchase_requisition_links();

CREATE OR REPLACE FUNCTION private.guard_purchase_requisition_item_write()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_company_id uuid;
  v_request_id uuid;
BEGIN
  v_company_id := CASE WHEN TG_OP='DELETE' THEN OLD.company_id ELSE NEW.company_id END;
  v_request_id := CASE WHEN TG_OP='DELETE' THEN OLD.requisition_id ELSE NEW.requisition_id END;

  IF NOT EXISTS (
    SELECT 1 FROM public.purchase_requisitions r
    WHERE r.company_id=v_company_id AND r.id=v_request_id AND r.status='draft'
  ) THEN
    RAISE EXCEPTION 'Purchase requisition lines can only be changed while the requisition is a draft'
      USING errcode='23514';
  END IF;

  IF TG_OP<>'DELETE' AND NEW.cost_code_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.cost_codes c
    WHERE c.company_id=NEW.company_id AND c.id=NEW.cost_code_id AND c.is_active
  ) THEN
    RAISE EXCEPTION 'Purchase requisition cost code must be active in this company'
      USING errcode='23514';
  END IF;

  IF TG_OP='DELETE' THEN RETURN OLD; END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION private.guard_purchase_requisition_item_write() FROM PUBLIC,anon,authenticated;

CREATE TRIGGER purchase_requisition_items_draft_only
BEFORE INSERT OR UPDATE OR DELETE ON public.purchase_requisition_items
FOR EACH ROW EXECUTE FUNCTION private.guard_purchase_requisition_item_write();

CREATE OR REPLACE FUNCTION private.record_purchase_requisition_status()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_note text;
BEGIN
  IF TG_OP='INSERT' THEN
    INSERT INTO public.purchase_requisition_status_history(
      company_id,requisition_id,from_status,to_status,note,changed_by
    ) VALUES(NEW.company_id,NEW.id,NULL,NEW.status,'Purchase requisition draft created',auth.uid());
  ELSIF NEW.status IS DISTINCT FROM OLD.status THEN
    v_note := CASE NEW.status
      WHEN 'submitted' THEN 'Purchase requisition submitted for approval'
      WHEN 'approved' THEN coalesce(NEW.decision_note,'Purchase requisition approved')
      WHEN 'rejected' THEN NEW.decision_note
      WHEN 'cancelled' THEN coalesce(NEW.decision_note,'Purchase requisition cancelled')
      ELSE 'Purchase requisition status changed'
    END;
    INSERT INTO public.purchase_requisition_status_history(
      company_id,requisition_id,from_status,to_status,note,changed_by
    ) VALUES(NEW.company_id,NEW.id,OLD.status,NEW.status,v_note,auth.uid());
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION private.record_purchase_requisition_status() FROM PUBLIC,anon,authenticated;

CREATE TRIGGER purchase_requisitions_record_status
AFTER INSERT OR UPDATE OF status ON public.purchase_requisitions
FOR EACH ROW EXECUTE FUNCTION private.record_purchase_requisition_status();

CREATE VIEW public.purchase_requisition_totals
WITH (security_invoker=true)
AS
SELECT r.company_id,r.id AS requisition_id,r.requisition_number,r.project_id,
  r.requested_by,r.needed_by,r.priority,r.purpose,r.status,r.created_at,
  coalesce(sum(i.estimated_line_total),0)::numeric(20,4) AS estimated_total,
  count(i.id)::integer AS line_count
FROM public.purchase_requisitions r
LEFT JOIN public.purchase_requisition_items i
  ON i.company_id=r.company_id AND i.requisition_id=r.id
GROUP BY r.company_id,r.id;

ALTER TABLE public.purchase_requisitions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.purchase_requisition_items ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.purchase_requisition_status_history ENABLE ROW LEVEL SECURITY;

INSERT INTO public.permissions(code,module,description) VALUES
  ('procurement.read','procurement','View purchase requisitions and their approval history'),
  ('procurement.manage','procurement','Create and maintain purchase requisition drafts and submit them'),
  ('procurement.approve','procurement','Approve or reject submitted purchase requisitions')
ON CONFLICT(code) DO NOTHING;

INSERT INTO public.role_permissions(role_id,permission_id)
SELECT r.id,p.id
FROM public.roles r
JOIN public.permissions p ON
  (p.code='procurement.read' AND r.code IN ('owner','admin','accountant','procurement_officer','project_manager','site_supervisor','viewer'))
  OR (p.code='procurement.manage' AND r.code IN ('owner','admin','accountant','procurement_officer','project_manager','site_supervisor'))
  OR (p.code='procurement.approve' AND r.code IN ('owner','admin'))
ON CONFLICT DO NOTHING;

CREATE POLICY purchase_requisitions_read ON public.purchase_requisitions
FOR SELECT TO authenticated
USING ((SELECT private.has_company_permission(company_id,'procurement.read')));

CREATE POLICY purchase_requisitions_insert_draft ON public.purchase_requisitions
FOR INSERT TO authenticated
WITH CHECK (
  status='draft' AND created_by=(SELECT auth.uid()) AND requested_by=(SELECT auth.uid())
  AND (SELECT private.has_company_permission(company_id,'procurement.manage'))
);

CREATE POLICY purchase_requisitions_update_draft ON public.purchase_requisitions
FOR UPDATE TO authenticated
USING (status='draft' AND (SELECT private.has_company_permission(company_id,'procurement.manage')))
WITH CHECK (status='draft' AND (SELECT private.has_company_permission(company_id,'procurement.manage')));

CREATE POLICY purchase_requisition_items_read ON public.purchase_requisition_items
FOR SELECT TO authenticated
USING ((SELECT private.has_company_permission(company_id,'procurement.read')));

CREATE POLICY purchase_requisition_items_insert_draft ON public.purchase_requisition_items
FOR INSERT TO authenticated
WITH CHECK (
  (SELECT private.has_company_permission(company_id,'procurement.manage'))
  AND EXISTS (
    SELECT 1 FROM public.purchase_requisitions r
    WHERE r.company_id=purchase_requisition_items.company_id
      AND r.id=purchase_requisition_items.requisition_id AND r.status='draft'
  )
);

CREATE POLICY purchase_requisition_items_update_draft ON public.purchase_requisition_items
FOR UPDATE TO authenticated
USING (
  (SELECT private.has_company_permission(company_id,'procurement.manage'))
  AND EXISTS (
    SELECT 1 FROM public.purchase_requisitions r
    WHERE r.company_id=purchase_requisition_items.company_id
      AND r.id=purchase_requisition_items.requisition_id AND r.status='draft'
  )
)
WITH CHECK (
  (SELECT private.has_company_permission(company_id,'procurement.manage'))
  AND EXISTS (
    SELECT 1 FROM public.purchase_requisitions r
    WHERE r.company_id=purchase_requisition_items.company_id
      AND r.id=purchase_requisition_items.requisition_id AND r.status='draft'
  )
);

CREATE POLICY purchase_requisition_items_delete_draft ON public.purchase_requisition_items
FOR DELETE TO authenticated
USING (
  (SELECT private.has_company_permission(company_id,'procurement.manage'))
  AND EXISTS (
    SELECT 1 FROM public.purchase_requisitions r
    WHERE r.company_id=purchase_requisition_items.company_id
      AND r.id=purchase_requisition_items.requisition_id AND r.status='draft'
  )
);

CREATE POLICY purchase_requisition_history_read ON public.purchase_requisition_status_history
FOR SELECT TO authenticated
USING ((SELECT private.has_company_permission(company_id,'procurement.read')));

REVOKE ALL ON public.purchase_requisitions,public.purchase_requisition_items,
  public.purchase_requisition_status_history,public.purchase_requisition_totals
FROM anon,authenticated;
GRANT SELECT ON public.purchase_requisitions,public.purchase_requisition_items,
  public.purchase_requisition_status_history,public.purchase_requisition_totals TO authenticated;
GRANT INSERT(company_id,project_id,requested_by,needed_by,priority,purpose)
  ON public.purchase_requisitions TO authenticated;
GRANT UPDATE(project_id,needed_by,priority,purpose)
  ON public.purchase_requisitions TO authenticated;
GRANT INSERT(company_id,requisition_id,line_number,description,unit,quantity,estimated_unit_cost,cost_code_id,notes)
  ON public.purchase_requisition_items TO authenticated;
GRANT UPDATE(line_number,description,unit,quantity,estimated_unit_cost,cost_code_id,notes)
  ON public.purchase_requisition_items TO authenticated;
GRANT DELETE ON public.purchase_requisition_items TO authenticated;


CREATE OR REPLACE FUNCTION private.save_purchase_requisition_draft(
  p_company_id uuid,p_requisition_id uuid,p_project_id uuid,p_needed_by date,
  p_priority text,p_purpose text,p_lines jsonb
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_request public.purchase_requisitions%ROWTYPE;
  v_line jsonb;
  v_description text;
  v_unit text;
  v_quantity numeric;
  v_unit_cost numeric;
  v_cost_code_id uuid;
  v_notes text;
  v_line_number integer := 0;
  v_total numeric(20,4);
  v_request_id uuid;
BEGIN
  IF v_user_id IS NULL THEN RAISE EXCEPTION 'Authentication is required' USING errcode='28000'; END IF;
  IF NOT private.has_company_permission(p_company_id,'procurement.manage') THEN
    RAISE EXCEPTION 'You do not have permission to manage purchase requisitions' USING errcode='42501';
  END IF;
  IF p_priority IS NULL OR p_priority NOT IN ('low','normal','high','urgent') THEN
    RAISE EXCEPTION 'Select a valid requisition priority' USING errcode='22023';
  END IF;
  IF p_purpose IS NULL OR length(btrim(p_purpose)) NOT BETWEEN 3 AND 1000 THEN
    RAISE EXCEPTION 'Provide a requisition purpose between 3 and 1000 characters' USING errcode='22023';
  END IF;
  IF p_lines IS NULL OR jsonb_typeof(p_lines) IS DISTINCT FROM 'array'
     OR jsonb_array_length(p_lines) NOT BETWEEN 1 AND 100 THEN
    RAISE EXCEPTION 'A requisition must contain between 1 and 100 lines' USING errcode='22023';
  END IF;
  IF p_needed_by IS NOT NULL AND p_needed_by < current_date THEN
    RAISE EXCEPTION 'Required-by date cannot be in the past' USING errcode='22023';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.projects p
    WHERE p.company_id=p_company_id AND p.id=p_project_id
      AND p.status NOT IN ('cancelled','completed')
  ) THEN RAISE EXCEPTION 'Select an active project in this company' USING errcode='23514'; END IF;

  IF p_requisition_id IS NULL THEN
    INSERT INTO public.purchase_requisitions(
      company_id,project_id,requested_by,needed_by,priority,purpose,created_by
    ) VALUES(p_company_id,p_project_id,v_user_id,p_needed_by,p_priority,btrim(p_purpose),v_user_id)
    RETURNING id INTO v_request_id;
  ELSE
    SELECT * INTO v_request FROM public.purchase_requisitions
    WHERE company_id=p_company_id AND id=p_requisition_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Purchase requisition not found' USING errcode='P0002'; END IF;
    IF v_request.status<>'draft' THEN
      RAISE EXCEPTION 'Only draft purchase requisitions can be edited' USING errcode='22023';
    END IF;
    UPDATE public.purchase_requisitions
    SET project_id=p_project_id,needed_by=p_needed_by,priority=p_priority,purpose=btrim(p_purpose)
    WHERE company_id=p_company_id AND id=p_requisition_id;
    v_request_id := p_requisition_id;
    DELETE FROM public.purchase_requisition_items
    WHERE company_id=p_company_id AND requisition_id=v_request_id;
  END IF;

  FOR v_line IN SELECT value FROM jsonb_array_elements(p_lines)
  LOOP
    v_line_number := v_line_number + 1;
    v_description := nullif(btrim(v_line->>'description'),'');
    v_unit := coalesce(nullif(btrim(v_line->>'unit'),''),'item');
    BEGIN
      v_quantity := (v_line->>'quantity')::numeric;
      v_unit_cost := coalesce(nullif(v_line->>'estimated_unit_cost','')::numeric,0);
      v_cost_code_id := nullif(v_line->>'cost_code_id','')::uuid;
    EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN
      RAISE EXCEPTION 'Requisition line % contains an invalid quantity, cost or cost code',v_line_number
        USING errcode='22023';
    END;
    v_notes := nullif(btrim(v_line->>'notes'),'');
    IF v_description IS NULL OR length(v_description)>500 OR length(v_unit)>30
       OR v_quantity IS NULL OR v_quantity<=0 OR v_quantity<>round(v_quantity,4)
       OR v_quantity>9999999999999999.9999
       OR v_unit_cost<0 OR v_unit_cost<>round(v_unit_cost,4)
       OR v_unit_cost>9999999999999999.9999
       OR (v_notes IS NOT NULL AND length(v_notes)>500) THEN
      RAISE EXCEPTION 'Requisition line % has invalid details or more than four decimal places',v_line_number
        USING errcode='22023';
    END IF;
    IF v_cost_code_id IS NOT NULL AND NOT EXISTS (
      SELECT 1 FROM public.cost_codes c
      WHERE c.company_id=p_company_id AND c.id=v_cost_code_id AND c.is_active
    ) THEN
      RAISE EXCEPTION 'Requisition line % has an inactive or invalid cost code',v_line_number
        USING errcode='23514';
    END IF;
    INSERT INTO public.purchase_requisition_items(
      company_id,requisition_id,line_number,description,unit,quantity,
      estimated_unit_cost,cost_code_id,notes
    ) VALUES(
      p_company_id,v_request_id,v_line_number,v_description,v_unit,v_quantity,
      v_unit_cost,v_cost_code_id,v_notes
    );
  END LOOP;

  SELECT coalesce(sum(i.estimated_line_total),0)::numeric(20,4) INTO v_total
  FROM public.purchase_requisition_items i
  WHERE i.company_id=p_company_id AND i.requisition_id=v_request_id;
  RETURN v_request_id;
END;
$$;
REVOKE ALL ON FUNCTION private.save_purchase_requisition_draft(uuid,uuid,uuid,date,text,text,jsonb) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION private.save_purchase_requisition_draft(uuid,uuid,uuid,date,text,text,jsonb) TO authenticated;

CREATE OR REPLACE FUNCTION public.save_purchase_requisition_draft(
  p_company_id uuid,p_requisition_id uuid,p_project_id uuid,p_needed_by date,
  p_priority text,p_purpose text,p_lines jsonb
)
RETURNS uuid
LANGUAGE sql SECURITY INVOKER SET search_path=''
AS $$ SELECT private.save_purchase_requisition_draft(
  p_company_id,p_requisition_id,p_project_id,p_needed_by,p_priority,p_purpose,p_lines
 ); $$;
REVOKE ALL ON FUNCTION public.save_purchase_requisition_draft(uuid,uuid,uuid,date,text,text,jsonb) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.save_purchase_requisition_draft(uuid,uuid,uuid,date,text,text,jsonb) TO authenticated;

CREATE OR REPLACE FUNCTION private.submit_purchase_requisition(
  p_company_id uuid,p_requisition_id uuid
)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_request public.purchase_requisitions%ROWTYPE;
  v_count integer;
  v_total numeric(20,4);
BEGIN
  IF v_user_id IS NULL THEN RAISE EXCEPTION 'Authentication is required' USING errcode='28000'; END IF;
  IF NOT private.has_company_permission(p_company_id,'procurement.manage') THEN
    RAISE EXCEPTION 'You do not have permission to submit purchase requisitions' USING errcode='42501';
  END IF;
  SELECT * INTO v_request FROM public.purchase_requisitions
  WHERE company_id=p_company_id AND id=p_requisition_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Purchase requisition not found' USING errcode='P0002'; END IF;
  IF v_request.status='submitted' THEN RETURN v_request.requisition_number; END IF;
  IF v_request.status<>'draft' THEN
    RAISE EXCEPTION 'Only draft purchase requisitions can be submitted' USING errcode='22023';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.projects p WHERE p.company_id=p_company_id
      AND p.id=v_request.project_id AND p.status NOT IN ('cancelled','completed')
  ) THEN RAISE EXCEPTION 'Purchase requisition project is not active' USING errcode='23514'; END IF;
  SELECT count(*)::integer,coalesce(sum(i.estimated_line_total),0)::numeric(20,4)
  INTO v_count,v_total
  FROM public.purchase_requisition_items i
  WHERE i.company_id=p_company_id AND i.requisition_id=p_requisition_id;
  IF EXISTS (
    SELECT 1
    FROM public.purchase_requisition_items i
    LEFT JOIN public.cost_codes c
      ON c.company_id=i.company_id AND c.id=i.cost_code_id
    WHERE i.company_id=p_company_id AND i.requisition_id=p_requisition_id
      AND i.cost_code_id IS NOT NULL
      AND (c.id IS NULL OR NOT c.is_active)
  ) THEN
    RAISE EXCEPTION 'Requisition contains an inactive or invalid cost code' USING errcode='23514';
  END IF;
  IF v_count=0 OR v_total<=0 THEN
    RAISE EXCEPTION 'Add at least one requisition line with a positive estimated total' USING errcode='23514';
  END IF;
  UPDATE public.purchase_requisitions
  SET status='submitted',submitted_by=v_user_id,submitted_at=now()
  WHERE company_id=p_company_id AND id=p_requisition_id AND status='draft';
  IF NOT FOUND THEN RAISE EXCEPTION 'Requisition status changed before submission'; END IF;
  INSERT INTO public.audit_logs(company_id,actor_user_id,action,entity_table,entity_id,old_values,new_values)
  VALUES(p_company_id,v_user_id,'purchase_requisition.submitted','purchase_requisitions',
    p_requisition_id::text,jsonb_build_object('status','draft'),
    jsonb_build_object('status','submitted','requisition_number',v_request.requisition_number,'estimated_total',v_total));
  RETURN v_request.requisition_number;
END;
$$;
REVOKE ALL ON FUNCTION private.submit_purchase_requisition(uuid,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION private.submit_purchase_requisition(uuid,uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.submit_purchase_requisition(p_company_id uuid,p_requisition_id uuid)
RETURNS text
LANGUAGE sql SECURITY INVOKER SET search_path=''
AS $$ SELECT private.submit_purchase_requisition(p_company_id,p_requisition_id); $$;
REVOKE ALL ON FUNCTION public.submit_purchase_requisition(uuid,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.submit_purchase_requisition(uuid,uuid) TO authenticated;

CREATE OR REPLACE FUNCTION private.decide_purchase_requisition(
  p_company_id uuid,p_requisition_id uuid,p_decision text,p_note text DEFAULT NULL
)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_request public.purchase_requisitions%ROWTYPE;
  v_total numeric(20,4);
BEGIN
  IF v_user_id IS NULL THEN RAISE EXCEPTION 'Authentication is required' USING errcode='28000'; END IF;
  IF p_decision IS NULL OR p_decision NOT IN ('approved','rejected') THEN
    RAISE EXCEPTION 'Decision must be approved or rejected' USING errcode='22023';
  END IF;
  IF p_decision='rejected' AND nullif(btrim(p_note),'') IS NULL THEN
    RAISE EXCEPTION 'A reason is required when rejecting a requisition' USING errcode='22023';
  END IF;
  IF NOT private.has_company_permission(p_company_id,'procurement.approve') THEN
    RAISE EXCEPTION 'You do not have permission to decide purchase requisitions' USING errcode='42501';
  END IF;
  SELECT * INTO v_request FROM public.purchase_requisitions
  WHERE company_id=p_company_id AND id=p_requisition_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Purchase requisition not found' USING errcode='P0002'; END IF;
  IF v_request.status='approved' AND p_decision='approved' THEN RETURN v_request.requisition_number; END IF;
  IF v_request.status<>'submitted' THEN
    RAISE EXCEPTION 'Only submitted purchase requisitions can be approved or rejected' USING errcode='22023';
  END IF;
  IF p_decision='approved' AND v_request.requested_by=v_user_id THEN
    RAISE EXCEPTION 'A requester cannot approve their own purchase requisition' USING errcode='42501';
  END IF;
  SELECT coalesce(sum(i.estimated_line_total),0)::numeric(20,4) INTO v_total
  FROM public.purchase_requisition_items i
  WHERE i.company_id=p_company_id AND i.requisition_id=p_requisition_id;
  UPDATE public.purchase_requisitions
  SET status=p_decision,decided_by=v_user_id,decided_at=now(),
      decision_note=nullif(btrim(p_note),'')
  WHERE company_id=p_company_id AND id=p_requisition_id AND status='submitted';
  IF NOT FOUND THEN RAISE EXCEPTION 'Requisition status changed before decision'; END IF;
  INSERT INTO public.audit_logs(company_id,actor_user_id,action,entity_table,entity_id,old_values,new_values)
  VALUES(p_company_id,v_user_id,'purchase_requisition.'||p_decision,'purchase_requisitions',
    p_requisition_id::text,jsonb_build_object('status','submitted'),
    jsonb_build_object('status',p_decision,'decision_note',nullif(btrim(p_note),''),'estimated_total',v_total));
  RETURN v_request.requisition_number;
END;
$$;
REVOKE ALL ON FUNCTION private.decide_purchase_requisition(uuid,uuid,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION private.decide_purchase_requisition(uuid,uuid,text,text) TO authenticated;

CREATE OR REPLACE FUNCTION public.decide_purchase_requisition(
  p_company_id uuid,p_requisition_id uuid,p_decision text,p_note text DEFAULT NULL
)
RETURNS text
LANGUAGE sql SECURITY INVOKER SET search_path=''
AS $$ SELECT private.decide_purchase_requisition(p_company_id,p_requisition_id,p_decision,p_note); $$;
REVOKE ALL ON FUNCTION public.decide_purchase_requisition(uuid,uuid,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.decide_purchase_requisition(uuid,uuid,text,text) TO authenticated;

COMMENT ON TABLE public.purchase_requisitions IS
  'Company-scoped internal purchase requests. Approval is not a purchase order and does not create a supplier commitment or accounting entry.';
COMMENT ON TABLE public.purchase_requisition_items IS
  'Requested goods/services with four-decimal quantities and estimated costs; no stock or ledger movement.';
COMMENT ON TABLE public.purchase_requisition_status_history IS
  'Append-only purchase requisition lifecycle history.';
