BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SELECT extensions.plan(28);

CREATE TEMP TABLE _pr_fixture (
  company_id uuid NOT NULL,
  owner_id uuid NOT NULL,
  requester_id uuid NOT NULL,
  outsider_id uuid NOT NULL,
  project_id uuid NOT NULL,
  cost_code_id uuid NOT NULL,
  requisition_id uuid
) ON COMMIT DROP;
GRANT SELECT,UPDATE ON _pr_fixture TO authenticated;
INSERT INTO _pr_fixture VALUES(gen_random_uuid(),gen_random_uuid(),gen_random_uuid(),gen_random_uuid(),gen_random_uuid(),gen_random_uuid(),NULL);

INSERT INTO auth.users(id,aud,role,email,encrypted_password,email_confirmed_at,raw_app_meta_data,raw_user_meta_data)
SELECT owner_id,'authenticated','authenticated','pr-owner-'||owner_id||'@example.test','',now(),'{}'::jsonb,'{}'::jsonb FROM _pr_fixture
UNION ALL
SELECT requester_id,'authenticated','authenticated','pr-requester-'||requester_id||'@example.test','',now(),'{}'::jsonb,'{}'::jsonb FROM _pr_fixture
UNION ALL
SELECT outsider_id,'authenticated','authenticated','pr-outsider-'||outsider_id||'@example.test','',now(),'{}'::jsonb,'{}'::jsonb FROM _pr_fixture;

INSERT INTO public.companies(id,legal_name,display_name,base_currency,country_code,created_by)
SELECT company_id,'Procurement Regression Test Ltd','Procurement Test','GHS','GH',owner_id FROM _pr_fixture;

INSERT INTO public.company_memberships(company_id,user_id,role_id,status,joined_at)
SELECT f.company_id,u.user_id,r.id,'active',now()
FROM _pr_fixture f
CROSS JOIN LATERAL (VALUES(f.owner_id,'owner'),(f.requester_id,'site_supervisor')) u(user_id,role_code)
JOIN public.roles r ON r.code=u.role_code;

INSERT INTO public.projects(id,company_id,project_code,name,currency_code,created_by)
SELECT project_id,company_id,'PR-TEST-001','Procurement Test Project','GHS',owner_id FROM _pr_fixture;

INSERT INTO public.cost_codes(id,company_id,code,name,category)
SELECT cost_code_id,company_id,'MAT-PR-001','Materials','materials' FROM _pr_fixture;

SELECT extensions.ok(to_regclass('public.purchase_requisitions') IS NOT NULL,'purchase requisition header exists');
SELECT extensions.ok(to_regclass('public.purchase_requisition_items') IS NOT NULL,'purchase requisition lines exist');
SELECT extensions.ok(to_regclass('public.purchase_requisition_status_history') IS NOT NULL,'purchase requisition status history exists');
SELECT extensions.ok((SELECT reloptions @> ARRAY['security_invoker=true'] FROM pg_class WHERE oid='public.purchase_requisition_totals'::regclass),'requisition totals view uses invoker security');
SELECT extensions.ok((SELECT relrowsecurity FROM pg_class WHERE oid='public.purchase_requisitions'::regclass),'requisition header RLS is enabled');
SELECT extensions.ok((SELECT relrowsecurity FROM pg_class WHERE oid='public.purchase_requisition_items'::regclass),'requisition line RLS is enabled');
SELECT extensions.ok((SELECT relrowsecurity FROM pg_class WHERE oid='public.purchase_requisition_status_history'::regclass),'requisition history RLS is enabled');

SELECT set_config('request.jwt.claim.sub',(SELECT requester_id::text FROM _pr_fixture),true);
SET LOCAL ROLE authenticated;

INSERT INTO public.purchase_requisitions(company_id,project_id,purpose,needed_by,priority)
SELECT company_id,project_id,'Purchase cement and reinforcement for foundation works',date '2027-01-15','high'
FROM _pr_fixture
RETURNING id;
UPDATE _pr_fixture SET requisition_id=(SELECT id FROM public.purchase_requisitions LIMIT 1);

SELECT extensions.is((SELECT requisition_number FROM public.purchase_requisitions WHERE id=(SELECT requisition_id FROM _pr_fixture)),'PRQ-0001','requisition reference is generated per company');
SELECT extensions.is((SELECT status FROM public.purchase_requisitions WHERE id=(SELECT requisition_id FROM _pr_fixture)),'draft','new requisition starts as draft');
SELECT extensions.is((SELECT count(*)::integer FROM public.purchase_requisition_status_history WHERE requisition_id=(SELECT requisition_id FROM _pr_fixture)),1,'draft creation is recorded in immutable status history');

SELECT extensions.throws_ok(
 format('SELECT public.submit_purchase_requisition(%L::uuid,%L::uuid)',(SELECT company_id FROM _pr_fixture),(SELECT requisition_id FROM _pr_fixture)),
 '23514','Add at least one requisition line with a positive estimated total',
 'empty requisitions cannot be submitted'
);

INSERT INTO public.purchase_requisition_items(company_id,requisition_id,line_number,description,unit,quantity,estimated_unit_cost,cost_code_id)
SELECT company_id,requisition_id,1,'Cement 42.5R','bag',100,95.5555,cost_code_id FROM _pr_fixture;

SELECT extensions.is((SELECT estimated_line_total FROM public.purchase_requisition_items WHERE requisition_id=(SELECT requisition_id FROM _pr_fixture)),9555.55::numeric,'estimated line total calculates to four decimal places');
SELECT extensions.is((SELECT estimated_total FROM public.purchase_requisition_totals WHERE requisition_id=(SELECT requisition_id FROM _pr_fixture)),9555.55::numeric,'requisition totals aggregate line estimates');

SELECT extensions.throws_ok(
 $$ INSERT INTO public.purchase_requisition_items(company_id,requisition_id,line_number,description,quantity,estimated_unit_cost)
    SELECT company_id,requisition_id,2,'Excess precision',1.00001,1 FROM _pr_fixture $$,
 '23514',NULL,'quantities reject more than four decimal places'
);

RESET ROLE;
UPDATE public.cost_codes SET is_active=false WHERE id=(SELECT cost_code_id FROM _pr_fixture);
SELECT set_config('request.jwt.claim.sub',(SELECT requester_id::text FROM _pr_fixture),true);
SET LOCAL ROLE authenticated;
SELECT extensions.throws_ok(
 format('SELECT public.submit_purchase_requisition(%L::uuid,%L::uuid)',(SELECT company_id FROM _pr_fixture),(SELECT requisition_id FROM _pr_fixture)),
 '23514','Requisition contains an inactive or invalid cost code',
 'submission revalidates cost codes after draft capture'
);
RESET ROLE;
UPDATE public.cost_codes SET is_active=true WHERE id=(SELECT cost_code_id FROM _pr_fixture);
SELECT set_config('request.jwt.claim.sub',(SELECT requester_id::text FROM _pr_fixture),true);
SET LOCAL ROLE authenticated;
SELECT public.submit_purchase_requisition((SELECT company_id FROM _pr_fixture),(SELECT requisition_id FROM _pr_fixture));
SELECT extensions.is((SELECT status FROM public.purchase_requisitions WHERE id=(SELECT requisition_id FROM _pr_fixture)),'submitted','requester can submit a complete requisition');
SELECT extensions.is((SELECT count(*)::integer FROM public.purchase_requisition_status_history WHERE requisition_id=(SELECT requisition_id FROM _pr_fixture)),2,'submission appends status history');
SELECT extensions.is((SELECT submitted_by FROM public.purchase_requisitions WHERE id=(SELECT requisition_id FROM _pr_fixture)),(SELECT requester_id FROM _pr_fixture),'submission records the authenticated requester');
SELECT extensions.is(public.submit_purchase_requisition((SELECT company_id FROM _pr_fixture),(SELECT requisition_id FROM _pr_fixture)),'PRQ-0001','repeated submission returns the existing requisition reference');

SELECT extensions.throws_ok(
 format('SELECT public.decide_purchase_requisition(%L::uuid,%L::uuid,%L,%L)',(SELECT company_id FROM _pr_fixture),(SELECT requisition_id FROM _pr_fixture),'approved',NULL),
 '42501','You do not have permission to decide purchase requisitions',
 'a site supervisor cannot approve without approval permission'
);

RESET ROLE;
SELECT set_config('request.jwt.claim.sub',(SELECT owner_id::text FROM _pr_fixture),true);
SET LOCAL ROLE authenticated;

SELECT extensions.throws_ok(
 format('SELECT public.decide_purchase_requisition(%L::uuid,%L::uuid,%L,%L)',(SELECT company_id FROM _pr_fixture),(SELECT requisition_id FROM _pr_fixture),'rejected',NULL),
 '22023','A reason is required when rejecting a requisition',
 'rejection requires a reason'
);

SELECT public.decide_purchase_requisition((SELECT company_id FROM _pr_fixture),(SELECT requisition_id FROM _pr_fixture),'approved','Approved for site procurement');
SELECT extensions.is((SELECT status FROM public.purchase_requisitions WHERE id=(SELECT requisition_id FROM _pr_fixture)),'approved','authorised owner can approve a submitted requisition');
SELECT extensions.is((SELECT decided_by FROM public.purchase_requisitions WHERE id=(SELECT requisition_id FROM _pr_fixture)),(SELECT owner_id FROM _pr_fixture),'approval records the authenticated approver');
SELECT extensions.is((SELECT count(*)::integer FROM public.purchase_requisition_status_history WHERE requisition_id=(SELECT requisition_id FROM _pr_fixture)),3,'approval appends immutable status history');
SELECT extensions.is(public.decide_purchase_requisition((SELECT company_id FROM _pr_fixture),(SELECT requisition_id FROM _pr_fixture),'approved',NULL),'PRQ-0001','repeated approval returns the already approved requisition');
SELECT extensions.is((SELECT count(*)::integer FROM public.purchase_requisitions WHERE company_id=(SELECT company_id FROM _pr_fixture)),1,'company member can read requisition');

RESET ROLE;
SELECT set_config('request.jwt.claim.sub',(SELECT outsider_id::text FROM _pr_fixture),true);
SET LOCAL ROLE authenticated;
SELECT extensions.is((SELECT count(*)::integer FROM public.purchase_requisitions WHERE company_id=(SELECT company_id FROM _pr_fixture)),0,'non-member cannot read requisitions');
SELECT extensions.throws_ok(
 format('SELECT public.submit_purchase_requisition(%L::uuid,%L::uuid)',(SELECT company_id FROM _pr_fixture),(SELECT requisition_id FROM _pr_fixture)),
 '42501','You do not have permission to submit purchase requisitions',
 'non-member cannot submit requisitions'
);

RESET ROLE;
SELECT * FROM extensions.finish();
ROLLBACK;
