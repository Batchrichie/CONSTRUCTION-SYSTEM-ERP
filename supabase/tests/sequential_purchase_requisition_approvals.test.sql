BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SELECT extensions.plan(23);

CREATE TEMP TABLE _seq_fixture (
  company_id uuid NOT NULL,
  owner_id uuid NOT NULL,
  admin_id uuid NOT NULL,
  requester_id uuid NOT NULL,
  submitter_id uuid NOT NULL,
  delegate_id uuid NOT NULL,
  owner_role_id uuid NOT NULL,
  admin_role_id uuid NOT NULL,
  project_id uuid NOT NULL,
  req1_id uuid,
  req2_id uuid,
  req3_id uuid,
  step1_id uuid,
  step2_id uuid
) ON COMMIT DROP;
GRANT SELECT,UPDATE ON _seq_fixture TO authenticated;
INSERT INTO _seq_fixture(company_id,owner_id,admin_id,requester_id,submitter_id,delegate_id,owner_role_id,admin_role_id,project_id)
SELECT gen_random_uuid(),gen_random_uuid(),gen_random_uuid(),gen_random_uuid(),gen_random_uuid(),gen_random_uuid(),
  ro.id,ra.id,gen_random_uuid()
FROM public.roles ro CROSS JOIN public.roles ra
WHERE ro.code='owner' AND ra.code='admin';

INSERT INTO auth.users(id,aud,role,email,encrypted_password,email_confirmed_at,raw_app_meta_data,raw_user_meta_data)
SELECT owner_id,'authenticated','authenticated','seq-owner-'||owner_id||'@example.test','',now(),'{}'::jsonb,'{}'::jsonb FROM _seq_fixture
UNION ALL
SELECT admin_id,'authenticated','authenticated','seq-admin-'||admin_id||'@example.test','',now(),'{}'::jsonb,'{}'::jsonb FROM _seq_fixture
UNION ALL
SELECT requester_id,'authenticated','authenticated','seq-requester-'||requester_id||'@example.test','',now(),'{}'::jsonb,'{}'::jsonb FROM _seq_fixture
UNION ALL
SELECT submitter_id,'authenticated','authenticated','seq-submitter-'||submitter_id||'@example.test','',now(),'{}'::jsonb,'{}'::jsonb FROM _seq_fixture
UNION ALL
SELECT delegate_id,'authenticated','authenticated','seq-delegate-'||delegate_id||'@example.test','',now(),'{}'::jsonb,'{}'::jsonb FROM _seq_fixture;

INSERT INTO public.companies(id,legal_name,display_name,base_currency,country_code,created_by)
SELECT company_id,'Sequential Approval Test Ltd','Sequential Approval Test','GHS','GH',owner_id FROM _seq_fixture;

INSERT INTO public.company_memberships(company_id,user_id,role_id,status,joined_at)
SELECT f.company_id,f.owner_id,f.owner_role_id,'active',now() FROM _seq_fixture f
UNION ALL SELECT f.company_id,f.admin_id,f.admin_role_id,'active',now() FROM _seq_fixture f
UNION ALL SELECT f.company_id,f.requester_id,r.id,'active',now() FROM _seq_fixture f JOIN public.roles r ON r.code='site_supervisor'
UNION ALL SELECT f.company_id,f.submitter_id,r.id,'active',now() FROM _seq_fixture f JOIN public.roles r ON r.code='project_manager'
UNION ALL SELECT f.company_id,f.delegate_id,r.id,'active',now() FROM _seq_fixture f JOIN public.roles r ON r.code='site_supervisor';

INSERT INTO public.projects(id,company_id,project_code,name,currency_code,created_by)
SELECT project_id,company_id,'SEQ-001','Sequential Test Project','GHS',owner_id FROM _seq_fixture;

SELECT extensions.ok(to_regclass('public.purchase_requisition_approval_step_history') IS NOT NULL,'append-only approval decision history table exists');
SELECT extensions.ok((SELECT relrowsecurity FROM pg_class WHERE oid='public.purchase_requisition_approval_step_history'::regclass),'approval decision history has RLS enabled');
SELECT extensions.ok(to_regprocedure('private.decide_purchase_requisition_step(uuid,uuid,uuid,text,text)') IS NOT NULL,'private sequential decision RPC exists');
SELECT extensions.ok(to_regprocedure('public.decide_purchase_requisition_step(uuid,uuid,uuid,text,text)') IS NOT NULL,'public sequential decision RPC exists');
SELECT extensions.ok(NOT has_function_privilege('anon','public.decide_purchase_requisition_step(uuid,uuid,uuid,text,text)','EXECUTE'),'anonymous users cannot execute sequential decision RPC');
SELECT extensions.ok(NOT has_table_privilege('authenticated','public.purchase_requisition_approval_step_history','INSERT'),'authenticated users cannot insert approval history directly');
SELECT extensions.ok(NOT has_table_privilege('authenticated','public.purchase_requisition_approval_step_history','UPDATE'),'authenticated users cannot update approval history directly');

SELECT set_config('request.jwt.claim.sub',(SELECT owner_id::text FROM _seq_fixture),true);
SET LOCAL ROLE authenticated;
SELECT public.create_purchase_approval_rule((SELECT company_id FROM _seq_fixture),1,(SELECT owner_role_id FROM _seq_fixture),0,10000,current_date,NULL);
SELECT public.create_purchase_approval_rule((SELECT company_id FROM _seq_fixture),2,(SELECT admin_role_id FROM _seq_fixture),0,10000,current_date,NULL);
SELECT public.create_purchase_approval_delegation(
  (SELECT company_id FROM _seq_fixture),(SELECT owner_id FROM _seq_fixture),(SELECT delegate_id FROM _seq_fixture),
  now()-interval '1 hour',now()+interval '1 day','Temporary approval cover'
);
RESET ROLE;

-- Request 1: requester prepares it; a project manager submits it.
SELECT set_config('request.jwt.claim.sub',(SELECT requester_id::text FROM _seq_fixture),true);
SET LOCAL ROLE authenticated;
INSERT INTO public.purchase_requisitions(company_id,project_id,purpose)
SELECT company_id,project_id,'Purchase site materials requiring two approval levels' FROM _seq_fixture
RETURNING id;
RESET ROLE;
UPDATE _seq_fixture SET req1_id=(SELECT id FROM public.purchase_requisitions WHERE purpose='Purchase site materials requiring two approval levels');
SELECT set_config('request.jwt.claim.sub',(SELECT requester_id::text FROM _seq_fixture),true);
SET LOCAL ROLE authenticated;
INSERT INTO public.purchase_requisition_items(company_id,requisition_id,line_number,description,unit,quantity,estimated_unit_cost)
SELECT company_id,req1_id,1,'Cement','bag',100,95 FROM _seq_fixture;
RESET ROLE;
SELECT set_config('request.jwt.claim.sub',(SELECT submitter_id::text FROM _seq_fixture),true);
SET LOCAL ROLE authenticated;
SELECT public.submit_purchase_requisition((SELECT company_id FROM _seq_fixture),(SELECT req1_id FROM _seq_fixture));
RESET ROLE;
UPDATE _seq_fixture SET
  step1_id=(SELECT id FROM public.purchase_requisition_approval_steps WHERE requisition_id=req1_id AND approval_level=1),
  step2_id=(SELECT id FROM public.purchase_requisition_approval_steps WHERE requisition_id=req1_id AND approval_level=2);

SELECT extensions.is((SELECT count(*)::integer FROM public.purchase_requisition_approval_steps WHERE requisition_id=(SELECT req1_id FROM _seq_fixture)),2,'submission snapshots both matching approval levels');
SELECT extensions.is((SELECT approval_level FROM public.purchase_requisition_approval_steps WHERE id=(SELECT step1_id FROM _seq_fixture)),1,'approval chain begins at level one');

SELECT set_config('request.jwt.claim.sub',(SELECT admin_id::text FROM _seq_fixture),true);
SET LOCAL ROLE authenticated;
SELECT extensions.throws_ok(
  format('SELECT public.decide_purchase_requisition_step(%L::uuid,%L::uuid,%L::uuid,%L,%L)',
    (SELECT company_id FROM _seq_fixture),(SELECT req1_id FROM _seq_fixture),(SELECT step2_id FROM _seq_fixture),'approved',NULL),
  '42501','Approval levels must be completed in sequence; only the current pending level can be decided',
  'level two cannot be approved before level one'
);
SELECT extensions.throws_ok(
  format('SELECT public.decide_purchase_requisition(%L::uuid,%L::uuid,%L,%L)',
    (SELECT company_id FROM _seq_fixture),(SELECT req1_id FROM _seq_fixture),'approved',NULL),
  '42501','This requisition uses sequential approval; decide the current approval step instead',
  'legacy approval RPC cannot bypass a configured sequential chain'
);
RESET ROLE;

SELECT set_config('request.jwt.claim.sub',(SELECT delegate_id::text FROM _seq_fixture),true);
SET LOCAL ROLE authenticated;
SELECT extensions.is(
  public.decide_purchase_requisition_step((SELECT company_id FROM _seq_fixture),(SELECT req1_id FROM _seq_fixture),(SELECT step1_id FROM _seq_fixture),'approved','Approved under delegated authority'),
  'PRQ-0001','active delegate can approve only the delegator-authorised first level'
);
SELECT extensions.is((SELECT delegated_from FROM public.purchase_requisition_approval_steps WHERE id=(SELECT step1_id FROM _seq_fixture)),
  (SELECT owner_id FROM _seq_fixture),'approval step records the delegator identity');
SELECT extensions.is(
  public.decide_purchase_requisition_step((SELECT company_id FROM _seq_fixture),(SELECT req1_id FROM _seq_fixture),(SELECT step1_id FROM _seq_fixture),'approved','Approved under delegated authority'),
  'PRQ-0001','retry of the same completed step is idempotent');
SELECT extensions.is((SELECT decision FROM public.purchase_requisition_approval_steps WHERE id=(SELECT step2_id FROM _seq_fixture)),
  'pending','idempotent retry does not approve or skip the next level');
RESET ROLE;

SELECT set_config('request.jwt.claim.sub',(SELECT admin_id::text FROM _seq_fixture),true);
SET LOCAL ROLE authenticated;
SELECT public.decide_purchase_requisition_step((SELECT company_id FROM _seq_fixture),(SELECT req1_id FROM _seq_fixture),(SELECT step2_id FROM _seq_fixture),'approved',NULL);
SELECT extensions.is((SELECT status FROM public.purchase_requisitions WHERE id=(SELECT req1_id FROM _seq_fixture)),
  'approved','requisition is approved only after the final level');
SELECT extensions.is((SELECT count(*)::integer FROM public.purchase_requisition_approval_step_history WHERE requisition_id=(SELECT req1_id FROM _seq_fixture)),
  2,'each sequential approval is retained in immutable event history');
RESET ROLE;
SELECT extensions.throws_ok(
  format('UPDATE public.purchase_requisition_approval_steps SET decision=%L WHERE id=%L::uuid',
    'pending',(SELECT step1_id FROM _seq_fixture)),
  '42501','A recorded approval decision cannot be changed',
  'a completed approval step cannot be reopened or rewritten'
);
SELECT extensions.throws_ok(
  format('UPDATE public.purchase_requisition_approval_step_history SET decision_note=%L WHERE requisition_id=%L::uuid',
    'tampered',(SELECT req1_id FROM _seq_fixture)),
  '42501','Approval decision history is append-only',
  'approval decision event history cannot be edited'
);

-- Request 2: rejection at level one stops the chain and skips later levels.
SELECT set_config('request.jwt.claim.sub',(SELECT requester_id::text FROM _seq_fixture),true);
SET LOCAL ROLE authenticated;
INSERT INTO public.purchase_requisitions(company_id,project_id,purpose)
SELECT company_id,project_id,'Second request to verify rejection stops routing' FROM _seq_fixture
RETURNING id;
RESET ROLE;
UPDATE _seq_fixture SET req2_id=(SELECT id FROM public.purchase_requisitions WHERE purpose='Second request to verify rejection stops routing');
SELECT set_config('request.jwt.claim.sub',(SELECT requester_id::text FROM _seq_fixture),true);
SET LOCAL ROLE authenticated;
INSERT INTO public.purchase_requisition_items(company_id,requisition_id,line_number,description,unit,quantity,estimated_unit_cost)
SELECT company_id,req2_id,1,'Rebar','tonne',1,5000 FROM _seq_fixture;
RESET ROLE;
SELECT set_config('request.jwt.claim.sub',(SELECT submitter_id::text FROM _seq_fixture),true);
SET LOCAL ROLE authenticated;
SELECT public.submit_purchase_requisition((SELECT company_id FROM _seq_fixture),(SELECT req2_id FROM _seq_fixture));
RESET ROLE;
UPDATE _seq_fixture SET step1_id=(SELECT id FROM public.purchase_requisition_approval_steps WHERE requisition_id=req2_id AND approval_level=1),
  step2_id=(SELECT id FROM public.purchase_requisition_approval_steps WHERE requisition_id=req2_id AND approval_level=2);

SELECT set_config('request.jwt.claim.sub',(SELECT owner_id::text FROM _seq_fixture),true);
SET LOCAL ROLE authenticated;
SELECT public.decide_purchase_requisition_step((SELECT company_id FROM _seq_fixture),(SELECT req2_id FROM _seq_fixture),(SELECT step1_id FROM _seq_fixture),'rejected','Insufficient supporting detail');
SELECT extensions.is((SELECT status FROM public.purchase_requisitions WHERE id=(SELECT req2_id FROM _seq_fixture)),
  'rejected','rejection immediately ends the requisition approval process');
SELECT extensions.is((SELECT decision FROM public.purchase_requisition_approval_steps WHERE id=(SELECT step2_id FROM _seq_fixture)),
  'skipped','later approval levels are marked skipped after rejection');
SELECT extensions.is((SELECT count(*)::integer FROM public.purchase_requisition_approval_step_history WHERE requisition_id=(SELECT req2_id FROM _seq_fixture) AND decision='skipped'),
  1,'skipped levels are recorded in immutable approval history');
RESET ROLE;

-- Request 3: the requester cannot approve their own request even when their role is authorised.
SELECT set_config('request.jwt.claim.sub',(SELECT owner_id::text FROM _seq_fixture),true);
SET LOCAL ROLE authenticated;
INSERT INTO public.purchase_requisitions(company_id,project_id,purpose)
SELECT company_id,project_id,'Self approval must be prevented' FROM _seq_fixture
RETURNING id;
RESET ROLE;
UPDATE _seq_fixture SET req3_id=(SELECT id FROM public.purchase_requisitions WHERE purpose='Self approval must be prevented');
SELECT set_config('request.jwt.claim.sub',(SELECT owner_id::text FROM _seq_fixture),true);
SET LOCAL ROLE authenticated;
INSERT INTO public.purchase_requisition_items(company_id,requisition_id,line_number,description,unit,quantity,estimated_unit_cost)
SELECT company_id,req3_id,1,'Equipment hire','day',1,2000 FROM _seq_fixture;
RESET ROLE;
SELECT set_config('request.jwt.claim.sub',(SELECT submitter_id::text FROM _seq_fixture),true);
SET LOCAL ROLE authenticated;
SELECT public.submit_purchase_requisition((SELECT company_id FROM _seq_fixture),(SELECT req3_id FROM _seq_fixture));
RESET ROLE;
UPDATE _seq_fixture SET step1_id=(SELECT id FROM public.purchase_requisition_approval_steps WHERE requisition_id=req3_id AND approval_level=1);
SELECT set_config('request.jwt.claim.sub',(SELECT owner_id::text FROM _seq_fixture),true);
SET LOCAL ROLE authenticated;
SELECT extensions.throws_ok(
  format('SELECT public.decide_purchase_requisition_step(%L::uuid,%L::uuid,%L::uuid,%L,%L)',
    (SELECT company_id FROM _seq_fixture),(SELECT req3_id FROM _seq_fixture),(SELECT step1_id FROM _seq_fixture),'approved',NULL),
  '42501','A requester or submitter cannot approve their own purchase requisition',
  'requester is blocked from approving their own requisition'
);

RESET ROLE;
SELECT * FROM extensions.finish();
ROLLBACK;
