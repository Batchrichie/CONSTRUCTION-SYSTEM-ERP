BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SELECT extensions.plan(14);

CREATE TEMP TABLE _approval_fixture (
  company_id uuid NOT NULL,
  owner_id uuid NOT NULL,
  delegate_id uuid NOT NULL,
  owner_role_id uuid NOT NULL,
  rule_id uuid,
  delegation_id uuid
) ON COMMIT DROP;
GRANT SELECT,UPDATE ON _approval_fixture TO authenticated;
INSERT INTO _approval_fixture(company_id,owner_id,delegate_id,owner_role_id)
SELECT gen_random_uuid(),gen_random_uuid(),gen_random_uuid(),r.id
FROM public.roles r WHERE r.code='owner';

INSERT INTO auth.users(id,aud,role,email,encrypted_password,email_confirmed_at,raw_app_meta_data,raw_user_meta_data)
SELECT owner_id,'authenticated','authenticated','approval-owner-'||owner_id||'@example.test','',now(),'{}'::jsonb,'{}'::jsonb FROM _approval_fixture
UNION ALL
SELECT delegate_id,'authenticated','authenticated','approval-delegate-'||delegate_id||'@example.test','',now(),'{}'::jsonb,'{}'::jsonb FROM _approval_fixture;

INSERT INTO public.companies(id,legal_name,display_name,base_currency,country_code,created_by)
SELECT company_id,'Approval Regression Ltd','Approval Test','GHS','GH',owner_id FROM _approval_fixture;

INSERT INTO public.company_memberships(company_id,user_id,role_id,status,joined_at)
SELECT f.company_id,f.owner_id,r.id,'active',now()
FROM _approval_fixture f JOIN public.roles r ON r.code='owner'
UNION ALL
SELECT f.company_id,f.delegate_id,r.id,'active',now()
FROM _approval_fixture f JOIN public.roles r ON r.code='site_supervisor';

SELECT extensions.ok(to_regprocedure('private.create_purchase_approval_rule(uuid,integer,uuid,numeric,numeric,date,date)') IS NOT NULL,'private rule creation RPC exists');
SELECT extensions.ok(to_regprocedure('private.deactivate_purchase_approval_rule(uuid,uuid)') IS NOT NULL,'private rule deactivation RPC exists');
SELECT extensions.ok(to_regprocedure('private.create_purchase_approval_delegation(uuid,uuid,uuid,timestamptz,timestamptz,text)') IS NOT NULL,'private delegation creation RPC exists');
SELECT extensions.ok(to_regprocedure('private.revoke_purchase_approval_delegation(uuid,uuid)') IS NOT NULL,'private delegation revocation RPC exists');
SELECT extensions.ok((SELECT relrowsecurity FROM pg_class WHERE oid='public.purchase_approval_rules'::regclass),'approval rules retain RLS');
SELECT extensions.ok((SELECT relrowsecurity FROM pg_class WHERE oid='public.purchase_approval_delegations'::regclass),'delegations retain RLS');
SELECT extensions.ok(NOT has_table_privilege('authenticated','public.purchase_approval_rules','INSERT'),'authenticated cannot insert approval rules directly');
SELECT extensions.ok(NOT has_table_privilege('authenticated','public.purchase_approval_delegations','UPDATE'),'authenticated cannot update delegations directly');

SELECT set_config('request.jwt.claim.sub',(SELECT owner_id::text FROM _approval_fixture),true);
SET LOCAL ROLE authenticated;

SELECT extensions.ok(
  public.create_purchase_approval_rule(
    (SELECT company_id FROM _approval_fixture),1,(SELECT owner_role_id FROM _approval_fixture),
    0,10000,date '2027-01-01',date '2027-12-31'
  ) IS NOT NULL,
  'authorised owner can create an effective-dated GHS approval rule'
);
UPDATE _approval_fixture SET rule_id=(
  SELECT id FROM public.purchase_approval_rules WHERE company_id=(SELECT company_id FROM _approval_fixture)
);
SELECT extensions.is((SELECT count(*)::integer FROM public.purchase_approval_rules
  WHERE company_id=(SELECT company_id FROM _approval_fixture) AND is_active),1,
  'approval rule is stored as active');

SELECT extensions.throws_ok(
  format('SELECT public.create_purchase_approval_rule(%L::uuid,1,%L::uuid,5000,15000,%L::date,%L::date)',
    (SELECT company_id FROM _approval_fixture),(SELECT owner_role_id FROM _approval_fixture),'2027-06-01','2027-12-31'),
  '23P01',NULL,'overlapping amount and effective-date bands are rejected'
);

SELECT extensions.ok(
  public.create_purchase_approval_delegation(
    (SELECT company_id FROM _approval_fixture),(SELECT owner_id FROM _approval_fixture),
    (SELECT delegate_id FROM _approval_fixture),timestamptz '2027-02-01 08:00:00+00',
    timestamptz '2027-02-07 17:00:00+00','Annual leave cover'
  ) IS NOT NULL,
  'authorised owner can create a time-bounded delegation to an active company member'
);
UPDATE _approval_fixture SET delegation_id=(
  SELECT id FROM public.purchase_approval_delegations WHERE company_id=(SELECT company_id FROM _approval_fixture)
);
SELECT extensions.is((SELECT count(*)::integer FROM public.purchase_approval_delegations
  WHERE id=(SELECT delegation_id FROM _approval_fixture) AND is_active),1,
  'delegation is stored with active status');

SELECT public.revoke_purchase_approval_delegation(
  (SELECT company_id FROM _approval_fixture),(SELECT delegation_id FROM _approval_fixture)
);
SELECT extensions.ok((SELECT NOT is_active AND revoked_at IS NOT NULL AND revoked_by=(SELECT owner_id FROM _approval_fixture)
  FROM public.purchase_approval_delegations WHERE id=(SELECT delegation_id FROM _approval_fixture)),
  'revocation preserves the delegation and records actor and timestamp');

RESET ROLE;
SELECT extensions.ok(NOT has_function_privilege('anon','private.create_purchase_approval_rule(uuid,integer,uuid,numeric,numeric,date,date)','EXECUTE'),
  'anonymous role cannot execute private approval configuration function');

SELECT * FROM extensions.finish();
ROLLBACK;
