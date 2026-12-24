BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SELECT extensions.plan(4);

INSERT INTO auth.users(id,aud,role,email,encrypted_password,email_confirmed_at,raw_app_meta_data,raw_user_meta_data)
VALUES
 ('91000000-0000-4000-8000-000000000951','authenticated','authenticated','phase95-viewer@example.test','',now(),'{}','{}');
INSERT INTO public.companies(id,legal_name,display_name,base_currency,country_code,created_by)
VALUES('92000000-0000-4000-8000-000000000951','Phase 9.5 Test Ltd','Phase 9.5 Test','GHS','GH','91000000-0000-4000-8000-000000000951');
INSERT INTO public.company_memberships(company_id,user_id,role_id,status,joined_at)
SELECT '92000000-0000-4000-8000-000000000951','91000000-0000-4000-8000-000000000951',r.id,'active',now()
FROM public.roles r WHERE r.code='viewer';

SELECT extensions.ok(
  has_function_privilege('authenticated','public.supplier_payables_ageing(uuid,date)','EXECUTE'),
  'authenticated users can invoke the permission-checked ageing report'
);
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub','91000000-0000-4000-8000-000000000951',true);
SELECT extensions.is(
  (SELECT count(*)::integer FROM public.supplier_payables_ageing('92000000-0000-4000-8000-000000000951','2026-12-24')),
  0,
  'supplier with no posted bills has no payable ageing rows'
);
SELECT extensions.throws_ok(
  $$ SELECT * FROM public.supplier_payables_ageing('92000000-0000-4000-8000-000000000951',NULL) $$,
  '22023','Company and reporting date are required',
  'null reporting date is rejected'
);
RESET ROLE;
SELECT set_config('request.jwt.claim.sub','',true);
SELECT extensions.throws_ok(
  $$ SELECT * FROM public.supplier_payables_ageing('92000000-0000-4000-8000-000000000951','2026-12-24') $$,
  '28000','Authentication is required',
  'anonymous execution is rejected'
);
SELECT * FROM extensions.finish();
ROLLBACK;
