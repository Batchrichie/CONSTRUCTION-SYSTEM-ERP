#!/usr/bin/env bash
set -Eeuo pipefail
DB_URL="\${SUPABASE_DB_URL:-postgresql://postgres:postgres@127.0.0.1:54322/postgres}"
COMPANY_ID="92000000-0000-4000-8000-000000000951"
USER_ID="91000000-0000-4000-8000-000000000951"
SUPPLIER_ID="93000000-0000-4000-8000-000000000951"
BILL_ID="96000000-0000-4000-8000-000000000951"
PAYMENT_A="97000000-0000-4000-8000-000000000951"
PAYMENT_B="97000000-0000-4000-8000-000000000952"
FY_ID="94000000-0000-4000-8000-000000000951"
PERIOD_ID="95000000-0000-4000-8000-000000000951"
A_LOG="$(mktemp)"
B_LOG="$(mktemp)"
A_PID=""
B_PID=""
cleanup() {
  for pid in "$A_PID" "$B_PID"; do
    if [[ -n "$pid" ]]; then kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; fi
  done
  psql "$DB_URL" -X -q -v ON_ERROR_STOP=1 <<SQL >/dev/null
DELETE FROM public.audit_logs WHERE company_id='$COMPANY_ID';
ALTER TABLE public.supplier_payment_allocations DISABLE TRIGGER USER;
DELETE FROM public.supplier_payment_allocations WHERE company_id='$COMPANY_ID';
ALTER TABLE public.supplier_payment_allocations ENABLE TRIGGER USER;
ALTER TABLE public.supplier_payment_status_history DISABLE TRIGGER USER;
DELETE FROM public.supplier_payment_status_history WHERE company_id='$COMPANY_ID';
ALTER TABLE public.supplier_payment_status_history ENABLE TRIGGER USER;
ALTER TABLE public.supplier_payments DISABLE TRIGGER USER;
DELETE FROM public.supplier_payments WHERE company_id='$COMPANY_ID';
ALTER TABLE public.supplier_payments ENABLE TRIGGER USER;
DELETE FROM public.supplier_bill_status_history WHERE company_id='$COMPANY_ID';
ALTER TABLE public.supplier_bill_items DISABLE TRIGGER USER;
DELETE FROM public.supplier_bill_items WHERE company_id='$COMPANY_ID';
ALTER TABLE public.supplier_bill_items ENABLE TRIGGER USER;
DELETE FROM public.supplier_bills WHERE company_id='$COMPANY_ID';
DELETE FROM public.journal_lines WHERE company_id='$COMPANY_ID';
DELETE FROM public.journal_entries WHERE company_id='$COMPANY_ID';
DELETE FROM public.business_parties WHERE company_id='$COMPANY_ID';
DELETE FROM public.chart_of_accounts WHERE company_id='$COMPANY_ID' AND parent_account_id IN
 (SELECT id FROM public.chart_of_accounts WHERE company_id='$COMPANY_ID' AND parent_account_id IS NOT NULL);
DELETE FROM public.chart_of_accounts WHERE company_id='$COMPANY_ID' AND parent_account_id IS NOT NULL;
DELETE FROM public.chart_of_accounts WHERE company_id='$COMPANY_ID';
DELETE FROM private.journal_number_counters WHERE company_id='$COMPANY_ID';
DELETE FROM public.accounting_periods WHERE company_id='$COMPANY_ID';
DELETE FROM public.fiscal_years WHERE company_id='$COMPANY_ID';
DELETE FROM public.company_memberships WHERE company_id='$COMPANY_ID';
DELETE FROM private.company_reference_sequences WHERE company_id='$COMPANY_ID';
DELETE FROM public.companies WHERE id='$COMPANY_ID';
DELETE FROM auth.users WHERE id='$USER_ID';
SQL
  rm -f "$A_LOG" "$B_LOG"
}
trap cleanup EXIT
echo "Creating a GHS 100 posted supplier bill and two GHS 80 posted payments..."
psql "$DB_URL" -X -q -v ON_ERROR_STOP=1 <<SQL
INSERT INTO auth.users(id,aud,role,email,encrypted_password,email_confirmed_at,created_at,updated_at)
VALUES('$USER_ID','authenticated','authenticated','phase94-allocation-race@example.test','test-password',now(),now(),now());
INSERT INTO public.companies(id,legal_name,display_name,base_currency,country_code,created_by)
VALUES('$COMPANY_ID','Phase 9.4 Allocation Race Ltd','Phase 9.4 Allocation Race','GHS','GH','$USER_ID');
SELECT private.seed_default_chart_of_accounts('$COMPANY_ID');
INSERT INTO public.company_memberships(company_id,user_id,role_id,status,joined_at)
SELECT '$COMPANY_ID','$USER_ID',id,'active',now() FROM public.roles WHERE code='accountant';
INSERT INTO public.business_parties(id,company_id,party_code,legal_name,is_supplier,status,created_by)
VALUES('$SUPPLIER_ID','$COMPANY_ID','P94-RACE','Allocation Race Supplier',true,'active','$USER_ID');
INSERT INTO public.fiscal_years(id,company_id,year_code,start_date,end_date,status,created_by)
VALUES('$FY_ID','$COMPANY_ID','FY2026','2026-01-01','2026-12-31','open','$USER_ID');
INSERT INTO public.accounting_periods(id,company_id,fiscal_year_id,period_number,period_name,start_date,end_date,status)
VALUES('$PERIOD_ID','$COMPANY_ID','$FY_ID',1,'Full year','2026-01-01','2026-12-31','open');
INSERT INTO public.supplier_bills(id,company_id,supplier_party_id,bill_date,currency_code,created_by)
VALUES('$BILL_ID','$COMPANY_ID','$SUPPLIER_ID','2026-06-01','GHS','$USER_ID');
INSERT INTO public.supplier_bill_items(company_id,bill_id,line_number,description,unit,quantity,unit_rate,account_id)
SELECT '$COMPANY_ID','$BILL_ID',1,'Materials','item',1,100,a.id
FROM public.chart_of_accounts a
WHERE a.company_id='$COMPANY_ID' AND a.account_type='asset'
 AND a.is_active AND a.is_postable AND NOT a.is_control_account
 AND coalesce(a.account_subtype,'') NOT IN ('cash','bank','mobile_money')
ORDER BY a.account_code LIMIT 1;
INSERT INTO public.supplier_payments(id,company_id,supplier_party_id,payment_date,currency_code,amount,payment_method,payment_account_id,created_by)
SELECT x.id,'$COMPANY_ID','$SUPPLIER_ID','2026-06-15','GHS',80,'cash',a.id,'$USER_ID'
FROM (VALUES ('$PAYMENT_A'::uuid),('$PAYMENT_B'::uuid)) x(id)
JOIN public.chart_of_accounts a ON a.company_id='$COMPANY_ID' AND a.account_code='1110';
SQL
psql "$DB_URL" -X -q -v ON_ERROR_STOP=1 <<SQL
SET ROLE authenticated;
SELECT set_config('request.jwt.claim.sub','$USER_ID',false);
SELECT public.approve_and_post_supplier_bill('$COMPANY_ID','$BILL_ID');
SELECT public.post_supplier_payment('$COMPANY_ID','$PAYMENT_A');
SELECT public.post_supplier_payment('$COMPANY_ID','$PAYMENT_B');
RESET ROLE;
SQL
echo "Session A allocates GHS 80 and holds the bill lock..."
PGAPPNAME=phase94_alloc_holder psql "$DB_URL" -X -Atq -v ON_ERROR_STOP=1 >"$A_LOG" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub','$USER_ID',true) IS NOT NULL;
SELECT public.allocate_supplier_payment('$COMPANY_ID','$PAYMENT_A','$BILL_ID',80,'phase94-race-request-a');
SELECT pg_sleep(8);
COMMIT;
SQL
A_PID=$!
holder_ready=0
for _ in $(seq 1 80); do
  if [[ "$(psql "$DB_URL" -X -Atq -c "SELECT count(*) FROM pg_stat_activity WHERE application_name='phase94_alloc_holder' AND wait_event='PgSleep'")" == "1" ]]; then holder_ready=1; break; fi
  sleep 0.1
done
if [[ "$holder_ready" != "1" ]]; then echo "FAIL: session A did not reach its allocation hold point."; cat "$A_LOG"; exit 1; fi
echo "Session B attempts another GHS 80 allocation against the same bill..."
PGAPPNAME=phase94_alloc_contender psql "$DB_URL" -X -Atq -v ON_ERROR_STOP=1 >"$B_LOG" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub','$USER_ID',true) IS NOT NULL;
SELECT public.allocate_supplier_payment('$COMPANY_ID','$PAYMENT_B','$BILL_ID',80,'phase94-race-request-b');
COMMIT;
SQL
B_PID=$!
contender_blocked=0
for _ in $(seq 1 60); do
  if [[ "$(psql "$DB_URL" -X -Atq -c "SELECT count(*) FROM pg_stat_activity WHERE application_name='phase94_alloc_contender' AND wait_event_type='Lock'")" == "1" ]]; then contender_blocked=1; break; fi
  sleep 0.1
done
if [[ "$contender_blocked" != "1" ]]; then echo "FAIL: session B was not observed waiting on the bill row lock."; cat "$A_LOG" "$B_LOG"; exit 1; fi
wait "$A_PID"; A_PID=""
set +e
wait "$B_PID"
B_STATUS=$?
set -e
B_PID=""
if [[ "$B_STATUS" -eq 0 ]] || ! grep -q "Allocation exceeds the supplier bill outstanding balance" "$B_LOG"; then
  echo "FAIL: second allocation was not rejected for exceeding the bill balance."; cat "$A_LOG" "$B_LOG"; exit 1
fi
RESULT="$(psql "$DB_URL" -X -Atq -v ON_ERROR_STOP=1 -c "
SELECT (SELECT count(*) FROM public.supplier_payment_allocations WHERE company_id='$COMPANY_ID' AND bill_id='$BILL_ID')
 || ':' || (SELECT coalesce(sum(amount),0) FROM public.supplier_payment_allocations WHERE company_id='$COMPANY_ID' AND bill_id='$BILL_ID')
 || ':' || (SELECT outstanding_amount FROM public.supplier_bill_balances WHERE company_id='$COMPANY_ID' AND bill_id='$BILL_ID');
")"
if [[ "$RESULT" != "1:80.0000:20.0000" ]]; then echo "FAIL: expected one allocation of 80 and outstanding balance 20; got '$RESULT'."; cat "$A_LOG" "$B_LOG"; exit 1; fi
echo "PASS: bill row locking serialized the competing allocation requests."
echo "PASS: only one GHS 80 allocation was recorded; the second GHS 80 request was rejected."
echo "PASS: the bill retains the correct GHS 20 outstanding balance."
