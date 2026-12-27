-- Phase 10.2.2: controlled approval policy and delegation management.
-- All writes occur through company-scoped private SECURITY DEFINER functions.
-- This does not change requisition decisions or activate sequential routing.

CREATE OR REPLACE FUNCTION private.create_purchase_approval_rule(
  p_company_id uuid,
  p_approval_level integer,
  p_role_id uuid,
  p_minimum_amount numeric,
  p_maximum_amount numeric,
  p_effective_from date,
  p_effective_to date DEFAULT NULL
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_rule_id uuid;
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Authentication is required' USING errcode='28000';
  END IF;
  IF p_company_id IS NULL OR p_role_id IS NULL OR p_effective_from IS NULL
     OR p_approval_level NOT BETWEEN 1 AND 10
     OR p_minimum_amount IS NULL OR p_minimum_amount < 0
     OR p_minimum_amount <> round(p_minimum_amount,4)
     OR (p_maximum_amount IS NOT NULL AND
         (p_maximum_amount <= p_minimum_amount OR p_maximum_amount <> round(p_maximum_amount,4)))
     OR (p_effective_to IS NOT NULL AND p_effective_to < p_effective_from) THEN
    RAISE EXCEPTION 'Approval rule details or amount range are invalid' USING errcode='22023';
  END IF;
  IF NOT private.has_company_permission(p_company_id,'procurement.approval.configure') THEN
    RAISE EXCEPTION 'You do not have permission to configure purchase approval rules' USING errcode='42501';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.roles r
    JOIN public.role_permissions rp ON rp.role_id=r.id
    JOIN public.permissions p ON p.id=rp.permission_id AND p.code='procurement.approve'
    WHERE r.id=p_role_id
  ) THEN
    RAISE EXCEPTION 'The selected role is not authorised to approve purchase requisitions' USING errcode='23514';
  END IF;

  -- Serialize overlap checks per company to prevent concurrent conflicting bands.
  PERFORM pg_advisory_xact_lock(hashtextextended(p_company_id::text,0));
  IF EXISTS (
    SELECT 1 FROM public.purchase_approval_rules r
    WHERE r.company_id=p_company_id
      AND r.is_active
      AND r.approval_level=p_approval_level
      AND daterange(r.effective_from,coalesce(r.effective_to + 1,'infinity'::date),'[)')
          && daterange(p_effective_from,coalesce(p_effective_to + 1,'infinity'::date),'[)')
      AND p_minimum_amount < coalesce(r.maximum_amount,'Infinity'::numeric)
      AND r.minimum_amount < coalesce(p_maximum_amount,'Infinity'::numeric)
  ) THEN
    RAISE EXCEPTION 'This approval level already has an overlapping amount band for the selected effective dates'
      USING errcode='23P01';
  END IF;

  INSERT INTO public.purchase_approval_rules(
    company_id,approval_level,role_id,minimum_amount,maximum_amount,effective_from,effective_to,created_by
  ) VALUES (
    p_company_id,p_approval_level,p_role_id,p_minimum_amount,p_maximum_amount,
    p_effective_from,p_effective_to,v_user_id
  ) RETURNING id INTO v_rule_id;

  INSERT INTO public.audit_logs(company_id,actor_user_id,action,entity_table,entity_id,old_values,new_values)
  VALUES(p_company_id,v_user_id,'purchase_approval_rule.created','purchase_approval_rules',v_rule_id::text,NULL,
    jsonb_build_object('approval_level',p_approval_level,'role_id',p_role_id,
      'minimum_amount',p_minimum_amount,'maximum_amount',p_maximum_amount,
      'effective_from',p_effective_from,'effective_to',p_effective_to,'is_active',true));
  RETURN v_rule_id;
END;
$$;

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

CREATE OR REPLACE FUNCTION private.create_purchase_approval_delegation(
  p_company_id uuid,p_delegator_user_id uuid,p_delegate_user_id uuid,
  p_starts_at timestamptz,p_ends_at timestamptz,p_reason text
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE v_user_id uuid := auth.uid(); v_delegation_id uuid;
BEGIN
  IF v_user_id IS NULL THEN RAISE EXCEPTION 'Authentication is required' USING errcode='28000'; END IF;
  IF p_company_id IS NULL OR p_delegator_user_id IS NULL OR p_delegate_user_id IS NULL
     OR p_delegator_user_id=p_delegate_user_id OR p_starts_at IS NULL OR p_ends_at IS NULL
     OR p_ends_at<=p_starts_at OR length(btrim(coalesce(p_reason,''))) NOT BETWEEN 3 AND 500 THEN
    RAISE EXCEPTION 'Delegation details, dates or reason are invalid' USING errcode='22023';
  END IF;
  IF NOT private.has_company_permission(p_company_id,'procurement.approval.delegate') THEN
    RAISE EXCEPTION 'You do not have permission to manage purchase approval delegations' USING errcode='42501';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.company_memberships
    WHERE company_id=p_company_id AND user_id=p_delegator_user_id AND status='active')
    OR NOT EXISTS (SELECT 1 FROM public.company_memberships
    WHERE company_id=p_company_id AND user_id=p_delegate_user_id AND status='active') THEN
    RAISE EXCEPTION 'Both delegator and delegate must be active members of this company' USING errcode='23514';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended(p_company_id::text,1));
  IF EXISTS (
    SELECT 1 FROM public.purchase_approval_delegations d
    WHERE d.company_id=p_company_id AND d.delegator_user_id=p_delegator_user_id
      AND d.is_active AND d.revoked_at IS NULL
      AND tstzrange(d.starts_at,d.ends_at,'[)') && tstzrange(p_starts_at,p_ends_at,'[)')
  ) THEN
    RAISE EXCEPTION 'The delegator already has an overlapping active delegation' USING errcode='23P01';
  END IF;

  INSERT INTO public.purchase_approval_delegations(
    company_id,delegator_user_id,delegate_user_id,starts_at,ends_at,reason,created_by
  ) VALUES (
    p_company_id,p_delegator_user_id,p_delegate_user_id,p_starts_at,p_ends_at,btrim(p_reason),v_user_id
  ) RETURNING id INTO v_delegation_id;

  INSERT INTO public.audit_logs(company_id,actor_user_id,action,entity_table,entity_id,old_values,new_values)
  VALUES(p_company_id,v_user_id,'purchase_approval_delegation.created','purchase_approval_delegations',v_delegation_id::text,NULL,
    jsonb_build_object('delegator_user_id',p_delegator_user_id,'delegate_user_id',p_delegate_user_id,
      'starts_at',p_starts_at,'ends_at',p_ends_at,'reason',btrim(p_reason)));
  RETURN v_delegation_id;
END;
$$;

CREATE OR REPLACE FUNCTION private.revoke_purchase_approval_delegation(
  p_company_id uuid,p_delegation_id uuid
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE v_user_id uuid := auth.uid(); v_delegation public.purchase_approval_delegations%ROWTYPE;
BEGIN
  IF v_user_id IS NULL THEN RAISE EXCEPTION 'Authentication is required' USING errcode='28000'; END IF;
  IF NOT private.has_company_permission(p_company_id,'procurement.approval.delegate') THEN
    RAISE EXCEPTION 'You do not have permission to manage purchase approval delegations' USING errcode='42501';
  END IF;
  SELECT * INTO v_delegation FROM public.purchase_approval_delegations
  WHERE company_id=p_company_id AND id=p_delegation_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Approval delegation not found' USING errcode='P0002'; END IF;
  IF v_delegation.is_active AND v_delegation.revoked_at IS NULL THEN
    UPDATE public.purchase_approval_delegations
    SET is_active=false,revoked_by=v_user_id,revoked_at=now()
    WHERE company_id=p_company_id AND id=p_delegation_id;
    INSERT INTO public.audit_logs(company_id,actor_user_id,action,entity_table,entity_id,old_values,new_values)
    VALUES(p_company_id,v_user_id,'purchase_approval_delegation.revoked','purchase_approval_delegations',p_delegation_id::text,
      jsonb_build_object('is_active',true),jsonb_build_object('is_active',false,'revoked_by',v_user_id,'revoked_at',now()));
  END IF;
END;
$$;

REVOKE ALL ON FUNCTION private.create_purchase_approval_rule(uuid,integer,uuid,numeric,numeric,date,date) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION private.deactivate_purchase_approval_rule(uuid,uuid) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION private.create_purchase_approval_delegation(uuid,uuid,uuid,timestamptz,timestamptz,text) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION private.revoke_purchase_approval_delegation(uuid,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION private.create_purchase_approval_rule(uuid,integer,uuid,numeric,numeric,date,date) TO authenticated;
GRANT EXECUTE ON FUNCTION private.deactivate_purchase_approval_rule(uuid,uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION private.create_purchase_approval_delegation(uuid,uuid,uuid,timestamptz,timestamptz,text) TO authenticated;
GRANT EXECUTE ON FUNCTION private.revoke_purchase_approval_delegation(uuid,uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.create_purchase_approval_rule(
  p_company_id uuid,p_approval_level integer,p_role_id uuid,p_minimum_amount numeric,
  p_maximum_amount numeric,p_effective_from date,p_effective_to date DEFAULT NULL
) RETURNS uuid LANGUAGE sql SECURITY INVOKER SET search_path=''
AS $$ SELECT private.create_purchase_approval_rule(
  p_company_id,p_approval_level,p_role_id,p_minimum_amount,p_maximum_amount,p_effective_from,p_effective_to
); $$;

CREATE OR REPLACE FUNCTION public.deactivate_purchase_approval_rule(p_company_id uuid,p_rule_id uuid)
RETURNS void LANGUAGE sql SECURITY INVOKER SET search_path=''
AS $$ SELECT private.deactivate_purchase_approval_rule(p_company_id,p_rule_id); $$;

CREATE OR REPLACE FUNCTION public.create_purchase_approval_delegation(
  p_company_id uuid,p_delegator_user_id uuid,p_delegate_user_id uuid,
  p_starts_at timestamptz,p_ends_at timestamptz,p_reason text
) RETURNS uuid LANGUAGE sql SECURITY INVOKER SET search_path=''
AS $$ SELECT private.create_purchase_approval_delegation(
  p_company_id,p_delegator_user_id,p_delegate_user_id,p_starts_at,p_ends_at,p_reason
); $$;

CREATE OR REPLACE FUNCTION public.revoke_purchase_approval_delegation(p_company_id uuid,p_delegation_id uuid)
RETURNS void LANGUAGE sql SECURITY INVOKER SET search_path=''
AS $$ SELECT private.revoke_purchase_approval_delegation(p_company_id,p_delegation_id); $$;

REVOKE ALL ON FUNCTION public.create_purchase_approval_rule(uuid,integer,uuid,numeric,numeric,date,date) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.deactivate_purchase_approval_rule(uuid,uuid) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.create_purchase_approval_delegation(uuid,uuid,uuid,timestamptz,timestamptz,text) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.revoke_purchase_approval_delegation(uuid,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.create_purchase_approval_rule(uuid,integer,uuid,numeric,numeric,date,date) TO authenticated;
GRANT EXECUTE ON FUNCTION public.deactivate_purchase_approval_rule(uuid,uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.create_purchase_approval_delegation(uuid,uuid,uuid,timestamptz,timestamptz,text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.revoke_purchase_approval_delegation(uuid,uuid) TO authenticated;

COMMENT ON FUNCTION public.create_purchase_approval_rule(uuid,integer,uuid,numeric,numeric,date,date) IS
  'Creates an effective-dated GHS approval amount band after company permission, role capability and overlap validation. Does not activate approval routing.';
COMMENT ON FUNCTION public.create_purchase_approval_delegation(uuid,uuid,uuid,timestamptz,timestamptz,text) IS
  'Creates a time-bounded company-member delegation with overlap prevention and audit history. It does not expand the delegator authority.';
