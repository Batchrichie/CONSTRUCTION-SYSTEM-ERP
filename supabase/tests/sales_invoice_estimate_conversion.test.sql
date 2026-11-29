BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SELECT extensions.plan(16);

INSERT INTO auth.users (
  id, aud, role, email, encrypted_password, email_confirmed_at,
  raw_app_meta_data, raw_user_meta_data
) VALUES
  ('91000000-0000-4000-8000-000000000008','authenticated','authenticated','phase83-accountant@example.test','',now(),'{}','{}'),
  ('91000000-0000-4000-8000-000000000009','authenticated','authenticated','phase83-viewer@example.test','',now(),'{}','{}');

INSERT INTO public.companies (
  id, legal_name, display_name, base_currency, country_code, created_by
) VALUES (
  '92000000-0000-4000-8000-000000000008',
  'Phase 8.3 Conversion Test Ltd','Phase 8.3 Conversion Test',
  'GHS','GH','91000000-0000-4000-8000-000000000008'
);

INSERT INTO public.company_memberships (company_id,user_id,role_id,status,joined_at)
SELECT '92000000-0000-4000-8000-000000000008', u.user_id, r.id, 'active', now()
FROM (VALUES
  ('91000000-0000-4000-8000-000000000008'::uuid,'accountant'),
  ('91000000-0000-4000-8000-000000000009'::uuid,'viewer')
) AS u(user_id,role_code)
JOIN public.roles r ON r.code=u.role_code;

INSERT INTO public.business_parties (
  id,company_id,party_code,legal_name,is_customer,status,created_by
) VALUES (
  '93000000-0000-4000-8000-000000000008',
  '92000000-0000-4000-8000-000000000008',
  'T83-CUST','Phase 8.3 Customer',true,'active',
  '91000000-0000-4000-8000-000000000008'
);

INSERT INTO public.projects (
  id,company_id,project_code,name,customer_party_id,currency_code,created_by
) VALUES (
  '95000000-0000-4000-8000-000000000008',
  '92000000-0000-4000-8000-000000000008',
  'T83-PROJ','Phase 8.3 Test Project',
  '93000000-0000-4000-8000-000000000008','GHS',
  '91000000-0000-4000-8000-000000000008'
);

INSERT INTO public.project_contracts (
  id,company_id,project_id,contract_ref,title,contract_value,
  currency_code,customer_party_id,created_by
) VALUES (
  '96000000-0000-4000-8000-000000000008',
  '92000000-0000-4000-8000-000000000008',
  '95000000-0000-4000-8000-000000000008',
  'T83-CONTRACT','Phase 8.3 Test Contract',350,
  'GHS','93000000-0000-4000-8000-000000000008',
  '91000000-0000-4000-8000-000000000008'
);

INSERT INTO public.estimates (
  id,company_id,estimate_number,revision_number,project_id,
  customer_party_id,project_contract_id,title,scope_notes,
  currency_code,discount_amount,tax_amount,status,approved_by,approved_at,created_by
) VALUES
  ('94000000-0000-4000-8000-000000000008',
   '92000000-0000-4000-8000-000000000008','T83-APPROVED',1,
   '95000000-0000-4000-8000-000000000008',
   '93000000-0000-4000-8000-000000000008',
   '96000000-0000-4000-8000-000000000008',
   'Approved building works','Approved scope notes',
   'GHS',25,15,'approved',
   '91000000-0000-4000-8000-000000000008',now(),
   '91000000-0000-4000-8000-000000000008'),
  ('94000000-0000-4000-8000-000000000009',
   '92000000-0000-4000-8000-000000000008','T83-DRAFT',1,null,
   '93000000-0000-4000-8000-000000000008',null,
   'Draft estimate',null,'GHS',0,0,'draft',null,null,
   '91000000-0000-4000-8000-000000000008'),
  ('94000000-0000-4000-8000-000000000010',
   '92000000-0000-4000-8000-000000000008','T83-EMPTY',1,null,
   '93000000-0000-4000-8000-000000000008',null,
   'Approved but empty estimate',null,'GHS',0,0,'approved',
   '91000000-0000-4000-8000-000000000008',now(),
   '91000000-0000-4000-8000-000000000008');

INSERT INTO public.estimate_sections (
  id,company_id,estimate_id,section_number,title,description,sort_order
) VALUES (
  '97000000-0000-4000-8000-000000000008',
  '92000000-0000-4000-8000-000000000008',
  '94000000-0000-4000-8000-000000000008',
  1,'Substructure','Foundation works',1
);

INSERT INTO public.estimate_items (
  id,company_id,estimate_id,section_id,item_number,description,
  unit,quantity,unit_rate,sort_order
) VALUES
  ('98000000-0000-4000-8000-000000000008',
   '92000000-0000-4000-8000-000000000008',
   '94000000-0000-4000-8000-000000000008',
   '97000000-0000-4000-8000-000000000008',
   '2.1','Concrete works','m3',3,50,2),
  ('98000000-0000-4000-8000-000000000009',
   '92000000-0000-4000-8000-000000000008',
   '94000000-0000-4000-8000-000000000008',
   '97000000-0000-4000-8000-000000000008',
   '1.1','Foundation excavation','m3',2,100,1);

SELECT ok(
  has_function_privilege('authenticated','public.convert_approved_estimate_to_invoice(uuid,uuid)','EXECUTE'),
  'authenticated users can call the controlled conversion RPC'
);

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub','91000000-0000-4000-8000-000000000008',true);

SELECT lives_ok(
  $$ SELECT public.convert_approved_estimate_to_invoice(
       '92000000-0000-4000-8000-000000000008',
       '94000000-0000-4000-8000-000000000008'
     ) $$,
  'an authorised accountant can convert an approved estimate'
);

RESET ROLE;

SELECT ok(
  EXISTS (
    SELECT 1 FROM public.sales_invoices i
    WHERE i.company_id='92000000-0000-4000-8000-000000000008'
      AND i.estimate_id='94000000-0000-4000-8000-000000000008'
      AND i.customer_party_id='93000000-0000-4000-8000-000000000008'
      AND i.project_id='95000000-0000-4000-8000-000000000008'
      AND i.project_contract_id='96000000-0000-4000-8000-000000000008'
      AND i.title='Approved building works'
      AND i.currency_code='GHS'
      AND i.discount_amount=25
      AND i.tax_amount=15
      AND i.notes='Approved scope notes'
      AND i.status='draft'
  ),
  'the draft invoice preserves customer, project, contract, title, currency and estimate adjustments'
);

SELECT is(
  (SELECT count(*)::integer FROM public.sales_invoice_items li
   JOIN public.sales_invoices i ON i.id=li.invoice_id
   WHERE i.estimate_id='94000000-0000-4000-8000-000000000008'),
  2,
  'every BOQ item is copied into the invoice'
);

SELECT ok(
  EXISTS (
    SELECT 1 FROM public.sales_invoice_items li
    JOIN public.sales_invoices i ON i.id=li.invoice_id
    WHERE i.estimate_id='94000000-0000-4000-8000-000000000008'
      AND li.line_number=1
      AND li.description='Foundation excavation'
      AND li.unit='m3' AND li.quantity=2 AND li.unit_rate=100
      AND li.source_estimate_item_id='98000000-0000-4000-8000-000000000009'
  ),
  'invoice lines preserve BOQ ordering, quantity, rate and source-item traceability'
);

SELECT is(
  (SELECT subtotal FROM public.sales_invoice_totals
   WHERE estimate_id='94000000-0000-4000-8000-000000000008'),
  350::numeric,
  'invoice subtotal equals the approved BOQ subtotal'
);

SELECT is(
  (SELECT total_amount FROM public.sales_invoice_totals
   WHERE estimate_id='94000000-0000-4000-8000-000000000008'),
  340::numeric,
  'invoice total carries forward estimate discount and tax'
);

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub','91000000-0000-4000-8000-000000000008',true);

SELECT is(
  public.convert_approved_estimate_to_invoice(
    '92000000-0000-4000-8000-000000000008',
    '94000000-0000-4000-8000-000000000008'
  ),
  (SELECT id FROM public.sales_invoices
   WHERE estimate_id='94000000-0000-4000-8000-000000000008'),
  'repeating conversion returns the original invoice id'
);

RESET ROLE;

SELECT is(
  (SELECT count(*)::integer FROM public.sales_invoices
   WHERE estimate_id='94000000-0000-4000-8000-000000000008'),
  1,
  'an estimate cannot produce duplicate invoices'
);

SELECT is(
  (SELECT status FROM public.estimates
   WHERE id='94000000-0000-4000-8000-000000000008'),
  'approved',
  'conversion leaves the approved source estimate unchanged'
);

SELECT is(
  (SELECT count(*)::integer FROM public.journal_entries
   WHERE company_id='92000000-0000-4000-8000-000000000008'),
  0,
  'converting an estimate to a draft invoice creates no journal entries'
);

SELECT is(
  (SELECT count(*)::integer FROM public.estimate_items
   WHERE estimate_id='94000000-0000-4000-8000-000000000008'),
  2,
  'conversion preserves all source BOQ items'
);

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub','91000000-0000-4000-8000-000000000008',true);

SELECT throws_ok(
  $$ SELECT public.convert_approved_estimate_to_invoice(
       '92000000-0000-4000-8000-000000000008',
       '94000000-0000-4000-8000-000000000009'
     ) $$,
  '22023',
  'Only approved estimates can be converted to an invoice',
  'draft estimates cannot be converted'
);

SELECT throws_ok(
  $$ SELECT public.convert_approved_estimate_to_invoice(
       '92000000-0000-4000-8000-000000000008',
       '94000000-0000-4000-8000-000000000010'
     ) $$,
  '23514',
  'Approved estimate must contain at least one priced BOQ item',
  'an approved estimate without priced BOQ items cannot be converted'
);

SELECT set_config('request.jwt.claim.sub','91000000-0000-4000-8000-000000000009',true);

SELECT throws_ok(
  $$ SELECT public.convert_approved_estimate_to_invoice(
       '92000000-0000-4000-8000-000000000008',
       '94000000-0000-4000-8000-000000000008'
     ) $$,
  '42501',
  'You do not have permission to create customer invoice drafts from estimates',
  'a read-only viewer cannot convert an estimate'
);

SELECT set_config('request.jwt.claim.sub','',true);

SELECT throws_ok(
  $$ SELECT public.convert_approved_estimate_to_invoice(
       '92000000-0000-4000-8000-000000000008',
       '94000000-0000-4000-8000-000000000008'
     ) $$,
  '28000',
  'Authentication is required',
  'conversion requires an authenticated user identity'
);

RESET ROLE;

SELECT * FROM extensions.finish();
ROLLBACK;
