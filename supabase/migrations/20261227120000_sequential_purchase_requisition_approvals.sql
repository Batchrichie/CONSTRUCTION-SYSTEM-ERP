-- Phase 10.2.3: sequential approval routing and delegated purchase approvals.
-- Approval steps are snapshotted at submission. This workflow creates no PO, bill,
-- inventory movement, payable, budget commitment or general-ledger journal.

CREATE TABLE public.purchase_requisition_approval_step_history (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE RESTRICT,
  requisition_id uuid NOT NULL,
  approval_step_id uuid NOT NULL,
  approval_level integer NOT NULL CHECK (approval_level BETWEEN 1 AND 10),
  decision text NOT NULL CHECK (decision IN ('approved','rejected','skipped')),
  actor_user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE RESTRICT,
  delegated_from uuid REFERENCES auth.users(id) ON DELETE RESTRICT,
  delegation_id uuid,
  decision_note text CHECK (decision_note IS NULL OR length(decision_note) <= 1000),
  decided_at timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (company_id,requisition_id)
    REFERENCES public.purchase_requisitions(company_id,id) ON DELETE RESTRICT,
  FOREIGN KEY (company_id,approval_step_id)
    REFERENCES public.purchase_requisition_approval_steps(company_id,id) ON DELETE RESTRICT,
  FOREIGN KEY (company_id,delegation_id)
    REFERENCES public.purchase_approval_delegations(company_id,id) ON DELETE RESTRICT
);

CREATE INDEX purchase_requisition_approval_history_request_idx
  ON public.purchase_requisition_approval_step_history(company_id,requisition_id,decided_at,approval_level);

ALTER TABLE public.purchase_requisition_approval_step_history ENABLE ROW LEVEL SECURITY;
CREATE POLICY purchase_requisition_approval_step_history_read
ON public.purchase_requisition_approval_step_history
FOR SELECT TO authenticated
USING ((SELECT private.has_company_permission(company_id,'procurement.read')));
REVOKE ALL ON public.purchase_requisition_approval_step_history FROM anon,authenticated;
GRANT SELECT ON public.purchase_requisition_approval_step_history TO authenticated;

CREATE OR REPLACE FUNCTION private.prevent_purchase_approval_history_mutation()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  RAISE EXCEPTION 'Approval decision history is append-only' USING errcode='42501';
END;
$$;
REVOKE ALL ON FUNCTION private.prevent_purchase_approval_history_mutation() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER purchase_requisition_approval_history_immutable
BEFORE UPDATE OR DELETE ON public.purchase_requisition_approval_step_history
FOR EACH ROW EXECUTE FUNCTION private.prevent_purchase_approval_history_mutation();

CREATE OR REPLACE FUNCTION private.guard_purchase_approval_step_decision()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF TG_OP='DELETE' THEN
    RAISE EXCEPTION 'Approval step history cannot be deleted' USING errcode='42501';
  END IF;
  IF OLD.decision <> 'pending' OR NEW.decision = 'pending' THEN
    RAISE EXCEPTION 'A recorded approval decision cannot be changed' USING errcode='42501';
  END IF;
  IF NEW.company_id IS DISTINCT FROM OLD.company_id
     OR NEW.requisition_id IS DISTINCT FROM OLD.requisition_id
     OR NEW.approval_rule_id IS DISTINCT FROM OLD.approval_rule_id
     OR NEW.approval_level IS DISTINCT FROM OLD.approval_level
     OR NEW.required_role_id IS DISTINCT FROM OLD.required_role_id
     OR NEW.assigned_approver_id IS DISTINCT FROM OLD.assigned_approver_id THEN
    RAISE EXCEPTION 'Approval step assignment is immutable' USING errcode='42501';
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION private.guard_purchase_approval_step_decision() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER purchase_approval_step_decision_guard
BEFORE UPDATE OR DELETE ON public.purchase_requisition_approval_steps
FOR EACH ROW EXECUTE FUNCTION private.guard_purchase_approval_step_decision();

-- Serialize submission's policy snapshot with rule creation/deactivation.
CREATE OR REPLACE FUNCTION private.deactivate_purchase_approval_rule(
  p_company_id uuid,p_rule_id uuid
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE v_user_id uuid := auth.uid(); v_rule public.purchase_approval_rules%ROWTYPE;
BEGIN
  IF v_user_id IS NULL THEN RAISE EXCEPTION 'Authentication is required' USING errcode='28000'; END IF;
  IF NOT private.has_company_permission(p_company_id,'procurement.approval.configure') THEN
    RAISE EXCEPTION 'You do not have permission to configure purchase approval rules' USING errcode='42501';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended(p_company_id::text,0));
  SELECT * INTO v_rule FROM public.purchase_approval_rules
  WHERE company_id=p_company_id AND id=p_rule_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Approval rule not found' USING errcode='P0002'; END IF;
  IF v_rule.is_active THEN
    UPDATE public.purchase_approval_rules SET is_active=false,updated_at=now()
    WHERE company_id=p_company_id AND id=p_rule_id;
    INSERT INTO public.audit_logs(company_id,actor_user_id,action,entity_table,entity_id,old_values,new_values)
    VALUES(p_company_id,v_user_id,'purchase_approval_rule.deactivated','purchase_approval_rules',p_rule_id::text,
      jsonb_build_object('is_active',true),jsonb_build_object('is_active',false));
  END IF;
END;
$$;
REVOKE ALL ON FUNCTION private.deactivate_purchase_approval_rule(uuid,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION private.deactivate_purchase_approval_rule(uuid,uuid) TO authenticated;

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
  v_policy_exists boolean;
  v_rule_count integer := 0;
  v_expected_level integer := 1;
  v_rule record;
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
    SELECT 1 FROM public.purchase_requisition_items i
    LEFT JOIN public.cost_codes c ON c.company_id=i.company_id AND c.id=i.cost_code_id
    WHERE i.company_id=p_company_id AND i.requisition_id=p_requisition_id
      AND i.cost_code_id IS NOT NULL AND (c.id IS NULL OR NOT c.is_active)
  ) THEN
    RAISE EXCEPTION 'Requisition contains an inactive or invalid cost code' USING errcode='23514';
  END IF;
  IF v_count=0 OR v_total<=0 THEN
    RAISE EXCEPTION 'Add at least one requisition line with a positive estimated total' USING errcode='23514';
  END IF;

  -- Lock the company's policy configuration while taking the approval-chain snapshot.
  -- Rule creation and deactivation use the same advisory lock.
  PERFORM pg_advisory_xact_lock(hashtextextended(p_company_id::text,0));

  -- A policy is considered configured only while at least one rule is effective.
  -- Before its first effective date, legacy owner/admin approval remains available.
  SELECT EXISTS (
    SELECT 1 FROM public.purchase_approval_rules r
    WHERE r.company_id=p_company_id AND r.is_active
      AND r.effective_from<=current_date
      AND (r.effective_to IS NULL OR r.effective_to>=current_date)
  ) INTO v_policy_exists;

  IF v_policy_exists THEN
    FOR v_rule IN
      SELECT r.* FROM public.purchase_approval_rules r
      WHERE r.company_id=p_company_id AND r.is_active
        AND r.effective_from<=current_date
        AND (r.effective_to IS NULL OR r.effective_to>=current_date)
        AND r.minimum_amount<=v_total
        AND (r.maximum_amount IS NULL OR v_total<r.maximum_amount)
      ORDER BY r.approval_level
    LOOP
      IF v_rule.approval_level<>v_expected_level THEN
        RAISE EXCEPTION 'Approval policy has a missing level for this requisition amount; configure consecutive levels starting at level 1'
          USING errcode='23514';
      END IF;
      IF NOT EXISTS (
        SELECT 1
        FROM public.company_memberships cm
        JOIN public.role_permissions rp ON rp.role_id=cm.role_id
        JOIN public.permissions p ON p.id=rp.permission_id AND p.code='procurement.approve'
        WHERE cm.company_id=p_company_id AND cm.role_id=v_rule.role_id AND cm.status='active'
      ) THEN
        RAISE EXCEPTION 'Approval level % has no active company member assigned to an authorised approver role',v_rule.approval_level
          USING errcode='23514';
      END IF;
      INSERT INTO public.purchase_requisition_approval_steps(
        company_id,requisition_id,approval_rule_id,approval_level,required_role_id
      ) VALUES(p_company_id,p_requisition_id,v_rule.id,v_rule.approval_level,v_rule.role_id);
      v_rule_count:=v_rule_count+1;
      v_expected_level:=v_expected_level+1;
    END LOOP;
    IF v_rule_count=0 THEN
      RAISE EXCEPTION 'No active approval amount band matches this requisition total; update the approval policy before submitting'
        USING errcode='23514';
    END IF;
  END IF;

  UPDATE public.purchase_requisitions
  SET status='submitted',submitted_by=v_user_id,submitted_at=now()
  WHERE company_id=p_company_id AND id=p_requisition_id AND status='draft';
  IF NOT FOUND THEN RAISE EXCEPTION 'Requisition status changed before submission'; END IF;
  INSERT INTO public.audit_logs(company_id,actor_user_id,action,entity_table,entity_id,old_values,new_values)
  VALUES(p_company_id,v_user_id,'purchase_requisition.submitted','purchase_requisitions',
    p_requisition_id::text,jsonb_build_object('status','draft'),
    jsonb_build_object('status','submitted','requisition_number',v_request.requisition_number,
      'estimated_total',v_total,'sequential_approval_levels',v_rule_count));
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

CREATE OR REPLACE FUNCTION private.decide_purchase_requisition_step(
  p_company_id uuid,p_requisition_id uuid,p_approval_step_id uuid,
  p_decision text,p_note text DEFAULT NULL
)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_request public.purchase_requisitions%ROWTYPE;
  v_step public.purchase_requisition_approval_steps%ROWTYPE;
  v_current public.purchase_requisition_approval_steps%ROWTYPE;
  v_delegation public.purchase_approval_delegations%ROWTYPE;
  v_next_pending boolean;
  v_total numeric(20,4);
  v_skip public.purchase_requisition_approval_steps%ROWTYPE;
BEGIN
  IF v_user_id IS NULL THEN RAISE EXCEPTION 'Authentication is required' USING errcode='28000'; END IF;
  IF p_decision IS NULL OR p_decision NOT IN ('approved','rejected') THEN
    RAISE EXCEPTION 'Decision must be approved or rejected' USING errcode='22023';
  END IF;
  IF p_decision='rejected' AND length(btrim(coalesce(p_note,''))) NOT BETWEEN 3 AND 1000 THEN
    RAISE EXCEPTION 'A reason is required when rejecting a requisition' USING errcode='22023';
  END IF;
  SELECT * INTO v_request FROM public.purchase_requisitions
  WHERE company_id=p_company_id AND id=p_requisition_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Purchase requisition not found' USING errcode='P0002'; END IF;
  SELECT * INTO v_step FROM public.purchase_requisition_approval_steps
  WHERE company_id=p_company_id AND requisition_id=p_requisition_id AND id=p_approval_step_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Approval step not found for this requisition' USING errcode='P0002'; END IF;

  -- Idempotent retry of the same completed step must never approve the next level.
  IF v_step.decision=p_decision AND v_step.acted_by=v_user_id THEN
    RETURN v_request.requisition_number;
  END IF;
  IF v_request.status<>'submitted' OR v_step.decision<>'pending' THEN
    RAISE EXCEPTION 'This approval step is no longer pending' USING errcode='22023';
  END IF;
  SELECT * INTO v_current FROM public.purchase_requisition_approval_steps
  WHERE company_id=p_company_id AND requisition_id=p_requisition_id AND decision='pending'
  ORDER BY approval_level LIMIT 1 FOR UPDATE;
  IF NOT FOUND OR v_current.id<>p_approval_step_id THEN
    RAISE EXCEPTION 'Approval levels must be completed in sequence; only the current pending level can be decided'
      USING errcode='42501';
  END IF;

  IF p_decision='approved' AND (v_request.requested_by=v_user_id OR v_request.submitted_by=v_user_id) THEN
    RAISE EXCEPTION 'A requester or submitter cannot approve their own purchase requisition' USING errcode='42501';
  END IF;

  -- Direct role membership is checked against the current permission assignment.
  IF NOT EXISTS (
    SELECT 1 FROM public.company_memberships cm
    JOIN public.role_permissions rp ON rp.role_id=cm.role_id
    JOIN public.permissions p ON p.id=rp.permission_id AND p.code='procurement.approve'
    WHERE cm.company_id=p_company_id AND cm.user_id=v_user_id
      AND cm.role_id=v_step.required_role_id AND cm.status='active'
  ) THEN
    -- A delegate inherits only the exact role authority of the delegator for
    -- this step, and only during the active, non-revoked delegation window.
    SELECT d.* INTO v_delegation
    FROM public.purchase_approval_delegations d
    JOIN public.company_memberships delegator
      ON delegator.company_id=d.company_id AND delegator.user_id=d.delegator_user_id
      AND delegator.role_id=v_step.required_role_id AND delegator.status='active'
    JOIN public.company_memberships delegate_member
      ON delegate_member.company_id=d.company_id AND delegate_member.user_id=d.delegate_user_id
      AND delegate_member.status='active'
    JOIN public.role_permissions rp ON rp.role_id=delegator.role_id
    JOIN public.permissions p ON p.id=rp.permission_id AND p.code='procurement.approve'
    WHERE d.company_id=p_company_id AND d.delegate_user_id=v_user_id
      AND d.is_active AND d.revoked_at IS NULL
      AND clock_timestamp()>=d.starts_at AND clock_timestamp()<d.ends_at
    ORDER BY d.starts_at DESC LIMIT 1 FOR UPDATE OF d;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'You are not an active approver for this level and have no valid delegation from an authorised approver'
        USING errcode='42501';
    END IF;
    -- Recheck after the row lock so a delegation that expires while waiting
    -- for a concurrent transaction cannot be used after its end time.
    IF NOT v_delegation.is_active OR v_delegation.revoked_at IS NOT NULL
       OR clock_timestamp()<v_delegation.starts_at OR clock_timestamp()>=v_delegation.ends_at THEN
      RAISE EXCEPTION 'The approval delegation has expired or been revoked' USING errcode='42501';
    END IF;
    IF p_decision='approved' AND
       (v_delegation.delegator_user_id=v_request.requested_by
        OR v_delegation.delegator_user_id=v_request.submitted_by) THEN
      RAISE EXCEPTION 'A requester or submitter cannot delegate approval of their own requisition' USING errcode='42501';
    END IF;
  END IF;

  UPDATE public.purchase_requisition_approval_steps
  SET decision=p_decision,acted_by=v_user_id,
      delegated_from=CASE WHEN v_delegation.id IS NULL THEN NULL ELSE v_delegation.delegator_user_id END,
      delegation_id=v_delegation.id,
      decision_note=nullif(btrim(p_note),''),decided_at=now()
  WHERE company_id=p_company_id AND id=p_approval_step_id AND decision='pending';

  INSERT INTO public.purchase_requisition_approval_step_history(
    company_id,requisition_id,approval_step_id,approval_level,decision,
    actor_user_id,delegated_from,delegation_id,decision_note
  ) VALUES(
    p_company_id,p_requisition_id,p_approval_step_id,v_step.approval_level,p_decision,
    v_user_id,CASE WHEN v_delegation.id IS NULL THEN NULL ELSE v_delegation.delegator_user_id END,
    v_delegation.id,nullif(btrim(p_note),'')
  );

  IF p_decision='rejected' THEN
    FOR v_skip IN
      SELECT * FROM public.purchase_requisition_approval_steps
      WHERE company_id=p_company_id AND requisition_id=p_requisition_id
        AND decision='pending' AND approval_level>v_step.approval_level
      ORDER BY approval_level FOR UPDATE
    LOOP
      UPDATE public.purchase_requisition_approval_steps
      SET decision='skipped',acted_by=v_user_id,decision_note='Skipped because an earlier approval level rejected the requisition.',
          decided_at=now()
      WHERE company_id=p_company_id AND id=v_skip.id AND decision='pending';
      INSERT INTO public.purchase_requisition_approval_step_history(
        company_id,requisition_id,approval_step_id,approval_level,decision,actor_user_id,decision_note
      ) VALUES(
        p_company_id,p_requisition_id,v_skip.id,v_skip.approval_level,'skipped',v_user_id,
        'Skipped because an earlier approval level rejected the requisition.'
      );
    END LOOP;
    SELECT coalesce(sum(i.estimated_line_total),0)::numeric(20,4) INTO v_total
    FROM public.purchase_requisition_items i
    WHERE i.company_id=p_company_id AND i.requisition_id=p_requisition_id;
    UPDATE public.purchase_requisitions
    SET status='rejected',decided_by=v_user_id,decided_at=now(),decision_note=btrim(p_note)
    WHERE company_id=p_company_id AND id=p_requisition_id AND status='submitted';
  ELSE
    SELECT EXISTS(
      SELECT 1 FROM public.purchase_requisition_approval_steps
      WHERE company_id=p_company_id AND requisition_id=p_requisition_id AND decision='pending'
    ) INTO v_next_pending;
    IF NOT v_next_pending THEN
      SELECT coalesce(sum(i.estimated_line_total),0)::numeric(20,4) INTO v_total
      FROM public.purchase_requisition_items i
      WHERE i.company_id=p_company_id AND i.requisition_id=p_requisition_id;
      UPDATE public.purchase_requisitions
      SET status='approved',decided_by=v_user_id,decided_at=now(),
          decision_note=nullif(btrim(p_note),'')
      WHERE company_id=p_company_id AND id=p_requisition_id AND status='submitted';
    END IF;
  END IF;

  INSERT INTO public.audit_logs(company_id,actor_user_id,action,entity_table,entity_id,old_values,new_values)
  VALUES(p_company_id,v_user_id,'purchase_requisition.approval_step_'||p_decision,
    'purchase_requisition_approval_steps',p_approval_step_id::text,
    jsonb_build_object('decision','pending','approval_level',v_step.approval_level),
    jsonb_build_object('decision',p_decision,'delegated_from',v_delegation.delegator_user_id,
      'delegation_id',v_delegation.id,'requisition_status',
      CASE WHEN p_decision='rejected' THEN 'rejected' WHEN v_next_pending THEN 'submitted' ELSE 'approved' END));
  RETURN v_request.requisition_number;
END;
$$;
REVOKE ALL ON FUNCTION private.decide_purchase_requisition_step(uuid,uuid,uuid,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION private.decide_purchase_requisition_step(uuid,uuid,uuid,text,text) TO authenticated;

CREATE OR REPLACE FUNCTION public.decide_purchase_requisition_step(
  p_company_id uuid,p_requisition_id uuid,p_approval_step_id uuid,
  p_decision text,p_note text DEFAULT NULL
)
RETURNS text
LANGUAGE sql SECURITY INVOKER SET search_path=''
AS $$ SELECT private.decide_purchase_requisition_step(
  p_company_id,p_requisition_id,p_approval_step_id,p_decision,p_note
); $$;
REVOKE ALL ON FUNCTION public.decide_purchase_requisition_step(uuid,uuid,uuid,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.decide_purchase_requisition_step(uuid,uuid,uuid,text,text) TO authenticated;

-- Keep the legacy RPC for pre-policy requisitions only; it cannot bypass a snapshotted chain.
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
  IF p_decision NOT IN ('approved','rejected') THEN RAISE EXCEPTION 'Decision must be approved or rejected' USING errcode='22023'; END IF;
  IF p_decision='rejected' AND nullif(btrim(p_note),'') IS NULL THEN
    RAISE EXCEPTION 'A reason is required when rejecting a requisition' USING errcode='22023';
  END IF;
  IF NOT private.has_company_permission(p_company_id,'procurement.approve') THEN
    RAISE EXCEPTION 'You do not have permission to decide purchase requisitions' USING errcode='42501';
  END IF;
  SELECT * INTO v_request FROM public.purchase_requisitions
  WHERE company_id=p_company_id AND id=p_requisition_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Purchase requisition not found' USING errcode='P0002'; END IF;
  IF EXISTS (SELECT 1 FROM public.purchase_requisition_approval_steps
    WHERE company_id=p_company_id AND requisition_id=p_requisition_id) THEN
    RAISE EXCEPTION 'This requisition uses sequential approval; decide the current approval step instead'
      USING errcode='42501';
  END IF;
  IF v_request.status=p_decision THEN RETURN v_request.requisition_number; END IF;
  IF v_request.status<>'submitted' THEN
    RAISE EXCEPTION 'Only submitted purchase requisitions can be approved or rejected' USING errcode='22023';
  END IF;
  IF p_decision='approved' AND (v_request.requested_by=v_user_id OR v_request.submitted_by=v_user_id) THEN
    RAISE EXCEPTION 'A requester or submitter cannot approve their own purchase requisition' USING errcode='42501';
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

COMMENT ON TABLE public.purchase_requisition_approval_step_history IS
  'Append-only decision events for sequential purchase requisition approvals, including delegated actor trace.';
COMMENT ON FUNCTION public.decide_purchase_requisition_step(uuid,uuid,uuid,text,text) IS
  'Records one sequential approval step; enforces current level, role authority, active delegation window, self-approval separation and immutable decision trace.';
