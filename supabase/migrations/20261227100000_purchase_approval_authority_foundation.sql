-- Phase 10.2.1: approval authority policy, delegation and decision-step foundations.
-- This migration introduces configuration/history storage only. It does not
-- change the Phase 10.1 single-approver decision RPC or create commitments.

CREATE TABLE public.purchase_approval_rules (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE RESTRICT,
  approval_level integer NOT NULL CHECK (approval_level BETWEEN 1 AND 10),
  role_id uuid NOT NULL REFERENCES public.roles(id) ON DELETE RESTRICT,
  minimum_amount numeric(20,4) NOT NULL DEFAULT 0
    CHECK (minimum_amount >= 0 AND minimum_amount = round(minimum_amount,4)),
  maximum_amount numeric(20,4)
    CHECK (maximum_amount IS NULL OR (maximum_amount > minimum_amount AND maximum_amount = round(maximum_amount,4))),
  effective_from date NOT NULL,
  effective_to date,
  is_active boolean NOT NULL DEFAULT true,
  created_by uuid NOT NULL DEFAULT auth.uid() REFERENCES auth.users(id) ON DELETE RESTRICT,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CHECK (effective_to IS NULL OR effective_to >= effective_from),
  UNIQUE (company_id,id),
  UNIQUE (company_id,approval_level,role_id,effective_from)
);

CREATE INDEX purchase_approval_rules_effective_idx
  ON public.purchase_approval_rules(company_id,is_active,effective_from,effective_to,approval_level);

CREATE TABLE public.purchase_approval_delegations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE RESTRICT,
  delegator_user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE RESTRICT,
  delegate_user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE RESTRICT,
  starts_at timestamptz NOT NULL,
  ends_at timestamptz NOT NULL,
  reason text NOT NULL CHECK (length(btrim(reason)) BETWEEN 3 AND 500),
  is_active boolean NOT NULL DEFAULT true,
  created_by uuid NOT NULL DEFAULT auth.uid() REFERENCES auth.users(id) ON DELETE RESTRICT,
  created_at timestamptz NOT NULL DEFAULT now(),
  revoked_by uuid REFERENCES auth.users(id) ON DELETE RESTRICT,
  revoked_at timestamptz,
  CHECK (delegate_user_id <> delegator_user_id),
  CHECK (ends_at > starts_at),
  CHECK ((revoked_at IS NULL AND revoked_by IS NULL) OR (revoked_at IS NOT NULL AND revoked_by IS NOT NULL)),
  UNIQUE (company_id,id)
);

CREATE INDEX purchase_approval_delegations_window_idx
  ON public.purchase_approval_delegations(company_id,delegator_user_id,starts_at,ends_at)
  WHERE is_active;

CREATE INDEX purchase_approval_delegations_delegate_idx
  ON public.purchase_approval_delegations(company_id,delegate_user_id,starts_at,ends_at)
  WHERE is_active;

CREATE TABLE public.purchase_requisition_approval_steps (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE RESTRICT,
  requisition_id uuid NOT NULL,
  approval_rule_id uuid,
  approval_level integer NOT NULL CHECK (approval_level BETWEEN 1 AND 10),
  required_role_id uuid NOT NULL REFERENCES public.roles(id) ON DELETE RESTRICT,
  assigned_approver_id uuid REFERENCES auth.users(id) ON DELETE RESTRICT,
  decision text NOT NULL DEFAULT 'pending'
    CHECK (decision IN ('pending','approved','rejected','skipped')),
  acted_by uuid REFERENCES auth.users(id) ON DELETE RESTRICT,
  delegated_from uuid REFERENCES auth.users(id) ON DELETE RESTRICT,
  delegation_id uuid,
  decision_note text CHECK (decision_note IS NULL OR length(decision_note) <= 1000),
  decided_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (company_id,requisition_id)
    REFERENCES public.purchase_requisitions(company_id,id) ON DELETE RESTRICT,
  FOREIGN KEY (company_id,approval_rule_id)
    REFERENCES public.purchase_approval_rules(company_id,id) ON DELETE RESTRICT,
  FOREIGN KEY (company_id,delegation_id)
    REFERENCES public.purchase_approval_delegations(company_id,id) ON DELETE RESTRICT,
  CHECK (
    (decision='pending' AND acted_by IS NULL AND decided_at IS NULL)
    OR (decision<>'pending' AND acted_by IS NOT NULL AND decided_at IS NOT NULL)
  ),
  CHECK ((delegation_id IS NULL AND delegated_from IS NULL) OR (delegation_id IS NOT NULL AND delegated_from IS NOT NULL)),
  UNIQUE (company_id,id),
  UNIQUE (company_id,requisition_id,approval_level)
);

CREATE INDEX purchase_requisition_approval_steps_queue_idx
  ON public.purchase_requisition_approval_steps(company_id,decision,approval_level,assigned_approver_id);

CREATE INDEX purchase_requisition_approval_steps_requisition_idx
  ON public.purchase_requisition_approval_steps(company_id,requisition_id,approval_level);

ALTER TABLE public.purchase_approval_rules ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.purchase_approval_delegations ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.purchase_requisition_approval_steps ENABLE ROW LEVEL SECURITY;

INSERT INTO public.permissions(code,module,description) VALUES
  ('procurement.approval.configure','procurement','Configure effective-dated purchase approval limits and approval levels'),
  ('procurement.approval.delegate','procurement','Create and revoke purchase approval delegations')
ON CONFLICT(code) DO NOTHING;

INSERT INTO public.role_permissions(role_id,permission_id)
SELECT r.id,p.id
FROM public.roles r
JOIN public.permissions p ON p.code IN ('procurement.approval.configure','procurement.approval.delegate')
WHERE r.code IN ('owner','admin')
ON CONFLICT DO NOTHING;

CREATE POLICY purchase_approval_rules_read ON public.purchase_approval_rules
FOR SELECT TO authenticated
USING ((SELECT private.has_company_permission(company_id,'procurement.read')));

CREATE POLICY purchase_approval_delegations_read ON public.purchase_approval_delegations
FOR SELECT TO authenticated
USING (
  (SELECT private.has_company_permission(company_id,'procurement.read'))
  AND (
    delegator_user_id=(SELECT auth.uid())
    OR delegate_user_id=(SELECT auth.uid())
    OR (SELECT private.has_company_permission(company_id,'procurement.approval.configure'))
  )
);

CREATE POLICY purchase_requisition_approval_steps_read ON public.purchase_requisition_approval_steps
FOR SELECT TO authenticated
USING ((SELECT private.has_company_permission(company_id,'procurement.read')));

REVOKE ALL ON public.purchase_approval_rules,public.purchase_approval_delegations,
  public.purchase_requisition_approval_steps FROM anon,authenticated;
GRANT SELECT ON public.purchase_approval_rules,public.purchase_approval_delegations,
  public.purchase_requisition_approval_steps TO authenticated;

COMMENT ON TABLE public.purchase_approval_rules IS
  'Effective-dated, company-scoped role and amount bands for sequential purchase requisition approvals. Configuration is performed only through privileged RPCs.';
COMMENT ON TABLE public.purchase_approval_delegations IS
  'Time-bounded, auditable purchase approval delegations. A delegation does not grant authority outside the delegator approval scope.';
COMMENT ON TABLE public.purchase_requisition_approval_steps IS
  'Immutable-in-lifecycle approval-step assignments and decisions for purchase requisitions. The active step workflow is introduced in the next Phase 10.2 slice.';
