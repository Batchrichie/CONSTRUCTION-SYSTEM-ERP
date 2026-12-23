BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SELECT extensions.plan(21);

INSERT INTO auth.users(id,aud,role,email,encrypted_password,email_confirmed_at,raw_app_meta_data,raw_user_meta_data)
VALUES
 ('91000000-0000-4000-8000-000000000921','authenticated','authenticated','phase92-accountant@example.test','',now(),'{}','{}'),
 ('91000000-0000-4000-8000-000000000922','authenticated','authenticated','phase92-viewer@example.test','',now(),'{}','{}');

INSERT INTO public.companies(id,legal_name,display_name,base_currency,country_code,created_by)
VALUES ('92000000-0000-4000-8000-000000000921','Phase 9.2 Test Ltd','Phase 9.2 Test','GHS','GH','91000000-0000-4000-8000-000000000921');
SELECT private.seed_default_chart_of_accounts('92000000-0000-4000-8000-000000000921');

INSERT INTO public.company_memberships(company_id,user_id,role_id,status,joined_at)
SELECT '92000000-0000-4000-8000-000000000921',u.user_id,r.id,'active',now()
FROM (VALUES
 ('91000000-0000-4000-8000-000000000921'::uuid,'accountant'),
 ('91000000-0000-4000-8000-000000000922'::uuid,'viewer')
) u(user_id,role_code)
JOIN public.roles r ON r.code=u.role_code;

INSERT INTO public.business_parties(id,company_id,party_code,legal_name,is_supplier,is_customer,status,created_by)
VALUES ('93000000-0000-4000-8000-000000000921','92000000-0000-4000-8000-000000000921','P92-S1','Phase 9.2 Supplier',true,false,'active','91000000-0000-4000-8000-000000000921');

INSERT INTO public.fiscal_years(id,company_id,year_code,start_date,end_date,status,created_by)
VALUES ('94000000-0000-4000-8000-000000000921','92000000-0000-4000-8000-000000000921','FY2026','2026-01-01','2026-12-31','open','91000000-0000-4000-8000-000000000921');
INSERT INTO public.accounting_periods(id,company_id,fiscal_year_id,period_number,period_name,start_date,end_date,status)
VALUES ('95000000-0000-4000-8000-000000000921','92000000-0000-4000-8000-000000000921','94000000-0000-4000-8000-000000000921',1,'January','2026-01-01','2026-01-31','open');

INSERT INTO public.projects(id,company_id,project_code,name,created_by)
VALUES (
 '96000000-0000-4000-8000-000000000921',
 '92000000-0000-4000-8000-000000000921',
 'P92-PROJ-1','Supplier Bill Cost Allocation Test',
 '91000000-0000-4000-8000-000000000921'
);

CREATE TEMP TABLE _phase92_bills(kind text PRIMARY KEY,bill_id uuid NOT NULL);
INSERT INTO public.supplier_bills(company_id,supplier_party_id,supplier_invoice_reference,bill_date,currency_code,tax_amount,created_by)
VALUES
 ('92000000-0000-4000-8000-000000000921','93000000-0000-4000-8000-000000000921','P92-VALID','2026-01-15','GHS',0,'91000000-0000-4000-8000-000000000921'),
 ('92000000-0000-4000-8000-000000000921','93000000-0000-4000-8000-000000000921','P92-TAX','2026-01-15','GHS',12,'91000000-0000-4000-8000-000000000921'),
 ('92000000-0000-4000-8000-000000000921','93000000-0000-4000-8000-000000000921','P92-USD','2026-01-15','USD',0,'91000000-0000-4000-8000-000000000921'),
 ('92000000-0000-4000-8000-000000000921','93000000-0000-4000-8000-000000000921','P92-CLOSED','2027-01-15','GHS',0,'91000000-0000-4000-8000-000000000921'),
 ('92000000-0000-4000-8000-000000000921','93000000-0000-4000-8000-000000000921','P92-DISCOUNT','2026-01-15','GHS',0,'91000000-0000-4000-8000-000000000921');
INSERT INTO _phase92_bills
SELECT CASE supplier_invoice_reference
 WHEN 'P92-VALID' THEN 'valid' WHEN 'P92-TAX' THEN 'tax'
 WHEN 'P92-USD' THEN 'foreign' WHEN 'P92-CLOSED' THEN 'closed'
 ELSE 'discount' END,id
FROM public.supplier_bills
WHERE company_id='92000000-0000-4000-8000-000000000921';
GRANT SELECT ON _phase92_bills TO authenticated;

INSERT INTO public.supplier_bill_items(company_id,bill_id,line_number,description,unit,quantity,unit_rate,account_id,project_id)
SELECT b.company_id,b.id,1,'Construction materials','bag',2,100,a.id,'96000000-0000-4000-8000-000000000921'
FROM public.supplier_bills b
JOIN public.chart_of_accounts a ON a.company_id=b.company_id
WHERE b.company_id='92000000-0000-4000-8000-000000000921'
  AND a.account_code='5100';

UPDATE public.supplier_bills SET discount_amount=5
WHERE id=(SELECT bill_id FROM _phase92_bills WHERE kind='discount');

SELECT extensions.ok(
 has_function_privilege('authenticated','public.approve_and_post_supplier_bill(uuid,uuid)','EXECUTE'),
 'authenticated users can call the controlled approval and posting RPC'
);
SELECT extensions.ok(
 EXISTS (SELECT 1 FROM public.role_permissions rp
   JOIN public.roles r ON r.id=rp.role_id
   JOIN public.permissions p ON p.id=rp.permission_id
   WHERE r.code='accountant' AND p.code='supplier_bills.approve'),
 'accountant role receives supplier bill approval permission'
);

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub','91000000-0000-4000-8000-000000000922',true);
SELECT extensions.throws_ok(
 $$ SELECT public.approve_and_post_supplier_bill('92000000-0000-4000-8000-000000000921',
      (SELECT bill_id FROM _phase92_bills WHERE kind='valid')) $$,
 '42501','You do not have permission to approve supplier bills for this company',
 'viewer cannot approve or post supplier bills'
);
SELECT set_config('request.jwt.claim.sub','91000000-0000-4000-8000-000000000921',true);

SELECT extensions.throws_ok(
 $$ SELECT public.approve_and_post_supplier_bill('92000000-0000-4000-8000-000000000921',
      (SELECT bill_id FROM _phase92_bills WHERE kind='tax')) $$,
 '22023','Tax-bearing supplier bills cannot be posted until effective-dated tax configuration and input-tax account mapping are available',
 'tax-bearing supplier bills remain blocked until tax configuration exists'
);
SELECT extensions.throws_ok(
 $$ SELECT public.approve_and_post_supplier_bill('92000000-0000-4000-8000-000000000921',
      (SELECT bill_id FROM _phase92_bills WHERE kind='foreign')) $$,
 '22023','Supplier bill currency must match the company base currency until foreign-currency payables are supported',
 'foreign-currency supplier bills are not posted at an assumed rate'
);
SELECT extensions.throws_ok(
 $$ SELECT public.approve_and_post_supplier_bill('92000000-0000-4000-8000-000000000921',
      (SELECT bill_id FROM _phase92_bills WHERE kind='closed')) $$,
 'P0001','No open accounting period covers the supplier bill date',
 'supplier bill posting is blocked outside an open accounting period'
);
SELECT extensions.throws_ok(
 $$ SELECT public.approve_and_post_supplier_bill('92000000-0000-4000-8000-000000000921',
      (SELECT bill_id FROM _phase92_bills WHERE kind='discount')) $$,
 '22023','Supplier bill discounts cannot be posted until discount allocation rules are configured',
 'discounts remain blocked until allocation rules are configured'
);
SELECT extensions.lives_ok(
 $$ SELECT public.approve_and_post_supplier_bill('92000000-0000-4000-8000-000000000921',
      (SELECT bill_id FROM _phase92_bills WHERE kind='valid')) $$,
 'authorised accountant approves and posts a valid supplier bill'
);
RESET ROLE;

SELECT extensions.is(
 (SELECT status FROM public.supplier_bills WHERE id=(SELECT bill_id FROM _phase92_bills WHERE kind='valid')),
 'posted','supplier bill moves to posted status'
);
SELECT extensions.ok(
 (SELECT approved_by IS NOT NULL AND approved_at IS NOT NULL AND posted_journal_entry_id IS NOT NULL
  FROM public.supplier_bills WHERE id=(SELECT bill_id FROM _phase92_bills WHERE kind='valid')),
 'supplier bill retains approval actor, time and posted journal link'
);
SELECT extensions.is(
 (SELECT status FROM public.journal_entries WHERE id=(
   SELECT posted_journal_entry_id FROM public.supplier_bills WHERE id=(SELECT bill_id FROM _phase92_bills WHERE kind='valid'))),
 'posted','supplier bill creates a posted journal entry'
);
SELECT extensions.is(
 (SELECT total_debit FROM public.journal_entries WHERE id=(
   SELECT posted_journal_entry_id FROM public.supplier_bills WHERE id=(SELECT bill_id FROM _phase92_bills WHERE kind='valid'))),
 200::numeric,'journal debit equals bill total'
);
SELECT extensions.is(
 (SELECT total_credit FROM public.journal_entries WHERE id=(
   SELECT posted_journal_entry_id FROM public.supplier_bills WHERE id=(SELECT bill_id FROM _phase92_bills WHERE kind='valid'))),
 200::numeric,'journal credit equals bill total'
);
SELECT extensions.is(
 (SELECT count(*)::integer FROM public.journal_lines WHERE journal_entry_id=(
   SELECT posted_journal_entry_id FROM public.supplier_bills WHERE id=(SELECT bill_id FROM _phase92_bills WHERE kind='valid'))),
 2,'journal contains expense/asset debit and Trade Payables credit'
);
SELECT extensions.is(
 (SELECT a.account_code FROM public.journal_lines l
  JOIN public.chart_of_accounts a ON a.company_id=l.company_id AND a.id=l.account_id
  WHERE l.journal_entry_id=(SELECT posted_journal_entry_id FROM public.supplier_bills WHERE id=(SELECT bill_id FROM _phase92_bills WHERE kind='valid'))
  ORDER BY l.line_number DESC LIMIT 1),
 '2110','credit line uses Trade Payables control account'
);
SELECT extensions.is(
 (SELECT count(*)::integer FROM public.supplier_bill_status_history
  WHERE bill_id=(SELECT bill_id FROM _phase92_bills WHERE kind='valid')),
 3,'draft, approved and posted transitions are retained in history'
);
SELECT extensions.is(
 (SELECT count(*)::integer FROM public.audit_logs
  WHERE entity_table='supplier_bills' AND entity_id=(SELECT bill_id::text FROM _phase92_bills WHERE kind='valid')
    AND action='supplier_bill.approved_and_posted'),
 1,'approval and posting creates one audit event'
);
SELECT extensions.is(
 public.approve_and_post_supplier_bill('92000000-0000-4000-8000-000000000921',
   (SELECT bill_id FROM _phase92_bills WHERE kind='valid')),
 (SELECT j.journal_number FROM public.journal_entries j
  JOIN public.supplier_bills b ON b.posted_journal_entry_id=j.id
  WHERE b.id=(SELECT bill_id FROM _phase92_bills WHERE kind='valid')),
 'repeated posting returns the original journal number'
);
SELECT extensions.is(
 (SELECT count(*)::integer FROM public.journal_entries
  WHERE idempotency_key='supplier-bill-post:'||(SELECT bill_id::text FROM _phase92_bills WHERE kind='valid')),
 1,'idempotent repeat does not create a duplicate journal'
);
SELECT extensions.is(
 (SELECT count(*)::integer FROM public.journal_lines l
  JOIN public.supplier_bills b ON b.posted_journal_entry_id=l.journal_entry_id
  WHERE b.id=(SELECT bill_id FROM _phase92_bills WHERE kind='valid') AND l.debit>0),
 1,'classified bill line debits its selected expense account'
);

SELECT extensions.is(
 (SELECT count(*)::integer
  FROM public.journal_line_cost_allocations a
  JOIN public.supplier_bills b ON b.company_id=a.company_id
  WHERE b.id=(SELECT bill_id FROM _phase92_bills WHERE kind='valid')
    AND a.attribution_scope='project'
    AND a.project_id='96000000-0000-4000-8000-000000000921'
    AND a.allocation_side='debit' AND a.amount=200),
 1,
 'supplier bill expense posting creates a full project cost allocation'
);

SELECT * FROM extensions.finish();
ROLLBACK;
