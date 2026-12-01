BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SELECT extensions.plan(10);

INSERT INTO auth.users(id,aud,role,email,encrypted_password,email_confirmed_at,raw_app_meta_data,raw_user_meta_data)
VALUES
 ('91000000-0000-4000-8000-000000000061','authenticated','authenticated','phase861-accountant@example.test','',now(),'{}','{}'),
 ('91000000-0000-4000-8000-000000000062','authenticated','authenticated','phase861-viewer@example.test','',now(),'{}','{}');

INSERT INTO public.companies(id,legal_name,display_name,base_currency,country_code,created_by)
VALUES('92000000-0000-4000-8000-000000000061','Phase 8.6.1 Test Ltd','Phase 8.6.1 Test','GHS','GH','91000000-0000-4000-8000-000000000061');
SELECT private.seed_default_chart_of_accounts('92000000-0000-4000-8000-000000000061');

INSERT INTO public.company_memberships(company_id,user_id,role_id,status,joined_at)
SELECT '92000000-0000-4000-8000-000000000061',u.user_id,r.id,'active',now()
FROM (VALUES
 ('91000000-0000-4000-8000-000000000061'::uuid,'accountant'),
 ('91000000-0000-4000-8000-000000000062'::uuid,'viewer')
) u(user_id,role_code) JOIN public.roles r ON r.code=u.role_code;

INSERT INTO public.business_parties(id,company_id,party_code,legal_name,is_customer,status,created_by)
VALUES('93000000-0000-4000-8000-000000000061','92000000-0000-4000-8000-000000000061','T861-C1','Credit Note Customer',true,'active','91000000-0000-4000-8000-000000000061');

INSERT INTO public.fiscal_years(id,company_id,year_code,start_date,end_date,status,created_by)
VALUES('94000000-0000-4000-8000-000000000061','92000000-0000-4000-8000-000000000061','FY2026','2026-01-01','2026-12-31','open','91000000-0000-4000-8000-000000000061');
INSERT INTO public.accounting_periods(id,company_id,fiscal_year_id,period_number,period_name,start_date,end_date,status)
VALUES('95000000-0000-4000-8000-000000000061','92000000-0000-4000-8000-000000000061','94000000-0000-4000-8000-000000000061',1,'Full year','2026-01-01','2026-12-31','open');

INSERT INTO public.sales_invoices(id,company_id,customer_party_id,title,invoice_date,currency_code,tax_amount,created_by)
VALUES
 ('96000000-0000-4000-8000-000000000061','92000000-0000-4000-8000-000000000061','93000000-0000-4000-8000-000000000061','Issued invoice','2026-06-01','GHS',0,'91000000-0000-4000-8000-000000000061'),
 ('96000000-0000-4000-8000-000000000062','92000000-0000-4000-8000-000000000061','93000000-0000-4000-8000-000000000061','Draft invoice','2026-06-01','GHS',0,'91000000-0000-4000-8000-000000000061');
INSERT INTO public.sales_invoice_items(company_id,invoice_id,line_number,description,unit,quantity,unit_rate)
VALUES
 ('92000000-0000-4000-8000-000000000061','96000000-0000-4000-8000-000000000061',1,'Construction work','item',1,500),
 ('92000000-0000-4000-8000-000000000061','96000000-0000-4000-8000-000000000061',2,'Finishing work','item',1,300),
 ('92000000-0000-4000-8000-000000000061','96000000-0000-4000-8000-000000000062',1,'Construction work','item',1,300);

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub','91000000-0000-4000-8000-000000000061',true);
SELECT public.issue_sales_invoice('92000000-0000-4000-8000-000000000061','96000000-0000-4000-8000-000000000061');

SELECT extensions.ok(
 has_table_privilege('authenticated','public.sales_credit_notes','SELECT,INSERT,UPDATE')
 AND has_table_privilege('authenticated','public.sales_credit_note_items','SELECT,INSERT,UPDATE,DELETE'),
 'authenticated role has only the intended credit-note workspace table privileges'
);
SELECT extensions.ok(
 has_function_privilege('authenticated','private.validate_sales_credit_note_links()','EXECUTE') IS FALSE,
 'authenticated role cannot directly execute the private validation trigger function'
);

CREATE TEMP TABLE _phase861_credit_note(id uuid);
WITH created AS (
  INSERT INTO public.sales_credit_notes(company_id,invoice_id,customer_party_id,credit_note_date,currency_code,reason,created_by)
  VALUES('92000000-0000-4000-8000-000000000061','96000000-0000-4000-8000-000000000061','93000000-0000-4000-8000-000000000061','2026-06-15','GHS','Returned materials','91000000-0000-4000-8000-000000000061')
  RETURNING id,credit_note_number
)
INSERT INTO _phase861_credit_note SELECT id FROM created;

SELECT extensions.is(
 (SELECT credit_note_number FROM public.sales_credit_notes WHERE id=(SELECT id FROM _phase861_credit_note)),
 'CN-000001','credit note number is assigned automatically'
);
SELECT extensions.is(
 (SELECT count(*)::integer FROM public.sales_credit_note_status_history WHERE credit_note_id=(SELECT id FROM _phase861_credit_note)),
 1,'initial draft status is recorded in immutable status history'
);

INSERT INTO public.sales_credit_note_items(company_id,credit_note_id,line_number,description,unit,quantity,unit_rate)
VALUES('92000000-0000-4000-8000-000000000061',(SELECT id FROM _phase861_credit_note),1,'Returned materials','item',1,100);
SELECT extensions.is(
 (SELECT total_amount FROM public.sales_credit_note_totals WHERE credit_note_id=(SELECT id FROM _phase861_credit_note)),
 100::numeric,'credit note total is calculated from its lines'
);

SELECT extensions.throws_ok(
 $$ INSERT INTO public.sales_credit_notes(company_id,invoice_id,customer_party_id,currency_code,reason,created_by)
    VALUES('92000000-0000-4000-8000-000000000061','96000000-0000-4000-8000-000000000062','93000000-0000-4000-8000-000000000061','GHS','Draft invoice credit','91000000-0000-4000-8000-000000000061') $$,
 '23514','A credit note must reference an issued customer invoice',
 'credit notes cannot reference a draft invoice'
);
SELECT extensions.throws_ok(
 $$ INSERT INTO public.sales_credit_notes(company_id,invoice_id,customer_party_id,currency_code,reason,created_by)
    VALUES('92000000-0000-4000-8000-000000000061','96000000-0000-4000-8000-000000000061','93000000-0000-4000-8000-000000000061','USD','Wrong currency','91000000-0000-4000-8000-000000000061') $$,
 '23514','Credit note currency must match the original invoice currency',
 'credit note currency must match its source invoice'
);
SELECT extensions.throws_ok(
 $$ INSERT INTO public.sales_credit_notes(company_id,invoice_id,customer_party_id,currency_code,reason,created_by)
    VALUES('92000000-0000-4000-8000-000000000061','96000000-0000-4000-8000-000000000061','93000000-0000-4000-8000-000000000061','GHS','x','91000000-0000-4000-8000-000000000061') $$,
 '23514','new row for relation "sales_credit_notes" violates check constraint "sales_credit_notes_reason_check"',
 'credit note reason is mandatory and meaningful'
);

SELECT extensions.throws_ok(
 $$ UPDATE public.sales_credit_notes SET status='issued' WHERE id=(SELECT id FROM _phase861_credit_note) $$,
 '42501','new row violates row-level security policy for table "sales_credit_notes"',
 'workspace users cannot directly issue a credit note by changing its status'
);

SELECT extensions.ok(
 (SELECT count(*)=0 FROM public.journal_entries WHERE source_module='sales_credit_notes'),
 'creating a credit note draft creates no journal entry'
);
RESET ROLE;
SELECT * FROM extensions.finish();
ROLLBACK;
