BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SELECT extensions.plan(25);

INSERT INTO auth.users(id,aud,role,email,encrypted_password,email_confirmed_at,raw_app_meta_data,raw_user_meta_data)
VALUES
 ('91000000-0000-4000-8000-000000000901','authenticated','authenticated','phase91-accountant@example.test','',now(),'{}','{}'),
 ('91000000-0000-4000-8000-000000000902','authenticated','authenticated','phase91-viewer@example.test','',now(),'{}','{}');

INSERT INTO public.companies(id,legal_name,display_name,base_currency,country_code,created_by)
VALUES ('92000000-0000-4000-8000-000000000901','Phase 9.1 Test Ltd','Phase 9.1 Test','GHS','GH','91000000-0000-4000-8000-000000000901');
SELECT private.seed_default_chart_of_accounts('92000000-0000-4000-8000-000000000901');

INSERT INTO public.company_memberships(company_id,user_id,role_id,status,joined_at)
SELECT '92000000-0000-4000-8000-000000000901',u.user_id,r.id,'active',now()
FROM (VALUES
 ('91000000-0000-4000-8000-000000000901'::uuid,'accountant'),
 ('91000000-0000-4000-8000-000000000902'::uuid,'viewer')
) u(user_id,role_code)
JOIN public.roles r ON r.code=u.role_code;

INSERT INTO public.business_parties(id,company_id,party_code,legal_name,is_supplier,is_customer,status,created_by)
VALUES
 ('93000000-0000-4000-8000-000000000901','92000000-0000-4000-8000-000000000901','P91-S1','Phase 9.1 Supplier',true,false,'active','91000000-0000-4000-8000-000000000901'),
 ('93000000-0000-4000-8000-000000000902','92000000-0000-4000-8000-000000000901','P91-C1','Customer Only Party',false,true,'active','91000000-0000-4000-8000-000000000901');

SELECT extensions.ok(to_regclass('public.supplier_bills') IS NOT NULL,'supplier bill header table exists');
SELECT extensions.ok(to_regclass('public.supplier_bill_items') IS NOT NULL,'supplier bill line table exists');
SELECT extensions.ok(to_regclass('public.supplier_bill_status_history') IS NOT NULL,'supplier bill status history table exists');
SELECT extensions.ok((SELECT reloptions @> ARRAY['security_invoker=true'] FROM pg_class WHERE oid='public.supplier_bill_totals'::regclass),'supplier bill totals view uses invoker security');
SELECT extensions.ok((SELECT relrowsecurity FROM pg_class WHERE oid='public.supplier_bills'::regclass),'supplier bill headers have RLS enabled');
SELECT extensions.ok((SELECT relrowsecurity FROM pg_class WHERE oid='public.supplier_bill_items'::regclass),'supplier bill lines have RLS enabled');
SELECT extensions.ok((SELECT relrowsecurity FROM pg_class WHERE oid='public.supplier_bill_status_history'::regclass),'supplier bill history has RLS enabled');

INSERT INTO public.supplier_bills(company_id,supplier_party_id,supplier_invoice_reference,bill_date,due_date,notes,created_by)
VALUES ('92000000-0000-4000-8000-000000000901','93000000-0000-4000-8000-000000000901','SUP-INV-001',date '2026-12-01',date '2026-12-31','Materials for site','91000000-0000-4000-8000-000000000901');

SELECT extensions.is((SELECT bill_number FROM public.supplier_bills WHERE supplier_invoice_reference='SUP-INV-001'),'BILL-0001','bill number is generated per company');
SELECT extensions.is((SELECT status FROM public.supplier_bills WHERE supplier_invoice_reference='SUP-INV-001'),'draft','new supplier bills remain drafts');
SELECT extensions.is((SELECT count(*)::integer FROM public.supplier_bill_status_history WHERE bill_id=(SELECT id FROM public.supplier_bills WHERE supplier_invoice_reference='SUP-INV-001')),1,'bill creation records its initial status');
SELECT extensions.is((SELECT to_status FROM public.supplier_bill_status_history WHERE bill_id=(SELECT id FROM public.supplier_bills WHERE supplier_invoice_reference='SUP-INV-001')),'draft','initial history records draft status');

INSERT INTO public.supplier_bill_items(company_id,bill_id,line_number,description,unit,quantity,unit_rate,account_id)
SELECT b.company_id,b.id,1,'Cement supply','bag',12.5,85.3333,a.id
FROM public.supplier_bills b
JOIN public.chart_of_accounts a ON a.company_id=b.company_id
WHERE b.supplier_invoice_reference='SUP-INV-001'
  AND a.account_type='expense' AND a.is_active AND a.is_postable
ORDER BY a.account_code
LIMIT 1;

SELECT extensions.is((SELECT line_total FROM public.supplier_bill_items li JOIN public.supplier_bills b ON b.id=li.bill_id WHERE b.supplier_invoice_reference='SUP-INV-001'),1066.6663::numeric,'bill line total is calculated to four decimal places');
SELECT extensions.is((SELECT subtotal FROM public.supplier_bill_totals WHERE supplier_invoice_reference='SUP-INV-001'),1066.6663::numeric,'bill subtotal sums generated line totals');
SELECT extensions.is((SELECT total_amount FROM public.supplier_bill_totals WHERE supplier_invoice_reference='SUP-INV-001'),1066.6663::numeric,'bill total applies discount and tax fields');

SELECT extensions.throws_ok(
 $$ INSERT INTO public.supplier_bills(company_id,supplier_party_id,created_by)
    VALUES ('92000000-0000-4000-8000-000000000901','93000000-0000-4000-8000-000000000902','91000000-0000-4000-8000-000000000901') $$,
 '23514','Bill supplier must be an active supplier in this company',
 'customer-only parties cannot be used as bill suppliers'
);

SELECT extensions.throws_ok(
 $$ INSERT INTO public.supplier_bill_items(company_id,bill_id,line_number,description,quantity,unit_rate,account_id)
    SELECT b.company_id,b.id,2,'Excess precision',1.00001,1,a.id
    FROM public.supplier_bills b CROSS JOIN LATERAL (
      SELECT id FROM public.chart_of_accounts
      WHERE company_id=b.company_id AND account_type='expense' AND is_active AND is_postable
      ORDER BY account_code LIMIT 1
    ) a WHERE b.supplier_invoice_reference='SUP-INV-001' $$,
 '23514',NULL,'bill quantities reject more than four decimal places'
);

SELECT extensions.throws_ok(
 $$ INSERT INTO public.supplier_bills(company_id,supplier_party_id,bill_date,due_date,created_by)
    VALUES ('92000000-0000-4000-8000-000000000901','93000000-0000-4000-8000-000000000901',date '2026-12-10',date '2026-12-09','91000000-0000-4000-8000-000000000901') $$,
 '23514',NULL,'bill due date cannot precede bill date'
);

SELECT extensions.throws_ok(
 $$ INSERT INTO public.supplier_bills(company_id,supplier_party_id,supplier_invoice_reference,created_by)
    VALUES ('92000000-0000-4000-8000-000000000901','93000000-0000-4000-8000-000000000901','sup-inv-001','91000000-0000-4000-8000-000000000901') $$,
 '23505',NULL,'duplicate supplier invoice references are rejected case-insensitively'
);

SELECT extensions.ok(
 has_table_privilege('authenticated','public.supplier_bills','SELECT')
 AND has_any_column_privilege('authenticated','public.supplier_bills','INSERT')
 AND NOT has_table_privilege('authenticated','public.supplier_bills','DELETE'),
 'supplier bill table grants expose only intended header operations'
);

SELECT extensions.ok(
 has_function_privilege('authenticated','private.has_company_permission(uuid,text)','EXECUTE'),
 'authenticated permission helper is available to enforce company-scoped policies'
);

SELECT extensions.is(
 (SELECT count(*)::integer FROM public.supplier_bill_items WHERE bill_id=(SELECT id FROM public.supplier_bills WHERE supplier_invoice_reference='SUP-INV-001')),
 1,
 'valid bill line is retained'
);

SELECT extensions.ok(
  EXISTS (
    SELECT 1 FROM pg_trigger
    WHERE tgrelid='public.supplier_bills'::regclass
      AND tgname='supplier_bills_touch_updated_at'
      AND NOT tgisinternal
  ),
  'supplier bill edits refresh updated_at'
);

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub','91000000-0000-4000-8000-000000000901',true);
SELECT extensions.is(
  (SELECT count(*)::integer FROM public.supplier_bills WHERE company_id='92000000-0000-4000-8000-000000000901'),
  1,
  'accountant can read bills in the company they belong to'
);
RESET ROLE;

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub','91000000-0000-4000-8000-000000000902',true);
SELECT extensions.is(
  (SELECT count(*)::integer FROM public.supplier_bills WHERE company_id='92000000-0000-4000-8000-000000000901'),
  1,
  'viewer can read supplier bills when granted read permission'
);
SELECT extensions.throws_ok(
 $$ INSERT INTO public.supplier_bills(company_id,supplier_party_id,created_by)
    VALUES ('92000000-0000-4000-8000-000000000901','93000000-0000-4000-8000-000000000901','91000000-0000-4000-8000-000000000902') $$,
 '42501',NULL,'viewer cannot create supplier bills without manage permission'
);
RESET ROLE;

SELECT * FROM extensions.finish();
ROLLBACK;
