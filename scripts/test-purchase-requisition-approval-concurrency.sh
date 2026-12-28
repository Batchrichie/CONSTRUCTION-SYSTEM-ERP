#!/usr/bin/env bash
set -Eeuo pipefail

# Disposable local Supabase database only. Never point this test at production.
DB_URL="${SUPABASE_DB_URL:-postgresql://postgres:postgres@127.0.0.1:54322/postgres}"
COMPANY_ID="92000000-0000-4000-8000-000000000024"
OWNER_ID="91000000-0000-4000-8000-000000000024"
REQUESTER_ID="91000000-0000-4000-8000-000000000025"
SUBMITTER_ID="91000000-0000-4000-8000-000000000026"
PROJECT_ID="93000000-0000-4000-8000-000000000024"
REQUEST_ID="94000000-0000-4000-8000-000000000024"
A_LOG="$(mktemp)"
B_LOG="$(mktemp)"
A_PID=""
B_PID=""

cleanup() {
  for pid in "$A_PID" "$B_PID"; do
    if [[ -n "$pid" ]]; then kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; fi
  done
  psql "$DB_URL" -X -q -v ON_ERROR_STOP=1 <<SQL >/dev/null
DELETE FROM public.purchase_requisition_approval_step_history WHERE company_id='$COMPANY_ID';
DELETE FROM public.purchase_requisition_approval_steps WHERE company_id='$COMPANY_ID';
DELETE FROM public.purchase_approval_delegations WHERE company_id='$COMPANY_ID';
DELETE FROM public.purchase_approval_rules WHERE company_id='$COMPANY_ID';
DELETE FROM public.audit_logs WHERE company_id='$COMPANY_ID';
DELETE FROM public.purchase_requisition_status_history WHERE company_id='$COMPANY_ID';
DELETE FROM public.purchase_requisition_items WHERE company_id='$COMPANY_ID';
DELETE FROM public.purchase_requisitions WHERE company_id='$COMPANY_ID';
DELETE FROM public.projects WHERE id='$PROJECT_ID';
DELETE FROM public.company_memberships WHERE company_id='$COMPANY_ID';
DELETE FROM public.companies WHERE id='$COMPANY_ID';
DELETE FROM auth.users WHERE id IN ('$OWNER_ID','$REQUESTER_ID','$SUBMITTER_ID');
SQL
  rm -f "$A_LOG" "$B_LOG"
}
trap cleanup EXIT

echo "Creating an isolated company, approval policy and submitted requisition..."
psql "$DB_URL" -X -q -v ON_ERROR_STOP=1 <<SQL
INSERT INTO auth.users(id,aud,role,email,encrypted_password,email_confirmed_at,created_at,updated_at)
VALUES
 ('$OWNER_ID','authenticated','authenticated','phase1024-owner@example.test','test-password',now(),now(),now()),
 ('$REQUESTER_ID','authenticated','authenticated','phase1024-requester@example.test','test-password',now(),now(),now()),
 ('$SUBMITTER_ID','authenticated','authenticated','phase1024-submitter@example.test','test-password',now(),now(),now());

INSERT INTO public.companies(id,legal_name,display_name,base_currency,country_code,created_by)
VALUES('$COMPANY_ID','Phase 10.2.4 Approval Race Ltd','Phase 10.2.4 Approval Race','GHS','GH','$OWNER_ID');

INSERT INTO public.company_memberships(company_id,user_id,role_id,status,joined_at)
SELECT '$COMPANY_ID'::uuid,'$OWNER_ID'::uuid,id,'active',now() FROM public.roles WHERE code='owner'
UNION ALL
SELECT '$COMPANY_ID'::uuid,'$REQUESTER_ID'::uuid,id,'active',now() FROM public.roles WHERE code='site_supervisor'
UNION ALL
SELECT '$COMPANY_ID'::uuid,'$SUBMITTER_ID'::uuid,id,'active',now() FROM public.roles WHERE code='project_manager';

INSERT INTO public.projects(id,company_id,project_code,name,currency_code,created_by)
VALUES('$PROJECT_ID','$COMPANY_ID','P1024-RACE','Approval Race Test Project','GHS','$OWNER_ID');

SET ROLE authenticated;
SELECT set_config('request.jwt.claim.sub','$OWNER_ID',false);
SELECT public.create_purchase_approval_rule('$COMPANY_ID',1,
  (SELECT id FROM public.roles WHERE code='owner'),0,10000,current_date,NULL);
RESET ROLE;

-- Seed the disposable fixture as the database owner. The application
-- intentionally does not grant authenticated users direct INSERT on this
-- table; the workflow under test begins with submission and approval.
INSERT INTO public.purchase_requisitions(id,company_id,project_id,purpose,requested_by)
VALUES('$REQUEST_ID','$COMPANY_ID','$PROJECT_ID','Concurrent approval idempotency test','$REQUESTER_ID');
INSERT INTO public.purchase_requisition_items(company_id,requisition_id,line_number,description,unit,quantity,estimated_unit_cost)
VALUES('$COMPANY_ID','$REQUEST_ID',1,'Cement','bag',10,95);

SET ROLE authenticated;
SELECT set_config('request.jwt.claim.sub','$SUBMITTER_ID',false);
SELECT public.submit_purchase_requisition('$COMPANY_ID','$REQUEST_ID');
RESET ROLE;
SQL

STEP_ID="$(psql "$DB_URL" -X -Atq -v ON_ERROR_STOP=1 -c \
  "SELECT id FROM public.purchase_requisition_approval_steps WHERE company_id='$COMPANY_ID' AND requisition_id='$REQUEST_ID' AND approval_level=1")"
if [[ -z "$STEP_ID" ]]; then echo "FAIL: submitted requisition has no first approval step."; exit 1; fi

echo "Session A approves the current step and holds its transaction open..."
PGAPPNAME=phase1024_approval_holder psql "$DB_URL" -X -q -v ON_ERROR_STOP=1 >"$A_LOG" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub','$OWNER_ID',true);
SELECT public.decide_purchase_requisition_step('$COMPANY_ID','$REQUEST_ID','$STEP_ID','approved','Concurrent approval test');
SELECT pg_sleep(7);
COMMIT;
SQL
A_PID=$!

holder_ready=0
for _ in $(seq 1 80); do
  if [[ "$(psql "$DB_URL" -X -Atq -c "SELECT count(*) FROM pg_stat_activity WHERE application_name='phase1024_approval_holder' AND wait_event='PgSleep'")" == "1" ]]; then
    holder_ready=1; break
  fi
  sleep 0.1
done
if [[ "$holder_ready" != "1" ]]; then
  echo "FAIL: session A did not reach the deliberate transaction hold point."
  cat "$A_LOG"
  exit 1
fi

echo "Session B retries the same actor's same decision while session A holds the row lock..."
PGAPPNAME=phase1024_approval_contender psql "$DB_URL" -X -q -v ON_ERROR_STOP=1 >"$B_LOG" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub','$OWNER_ID',true);
SELECT public.decide_purchase_requisition_step('$COMPANY_ID','$REQUEST_ID','$STEP_ID','approved','Concurrent approval test');
COMMIT;
SQL
B_PID=$!

contender_blocked=0
for _ in $(seq 1 60); do
  if [[ "$(psql "$DB_URL" -X -Atq -c "SELECT count(*) FROM pg_stat_activity WHERE application_name='phase1024_approval_contender' AND wait_event_type='Lock'")" == "1" ]]; then
    contender_blocked=1; break
  fi
  sleep 0.1
done
if [[ "$contender_blocked" != "1" ]]; then
  echo "FAIL: session B was not observed waiting behind session A's approval lock."
  cat "$A_LOG" "$B_LOG"
  exit 1
fi

wait "$A_PID"; A_PID=""
wait "$B_PID"; B_PID=""

RESULT="$(psql "$DB_URL" -X -Atq -v ON_ERROR_STOP=1 -c "
SELECT r.status || ':' || s.decision || ':' ||
 (SELECT count(*) FROM public.purchase_requisition_approval_step_history h
  WHERE h.company_id='$COMPANY_ID' AND h.requisition_id='$REQUEST_ID'
    AND h.approval_step_id='$STEP_ID' AND h.decision='approved')
FROM public.purchase_requisitions r
JOIN public.purchase_requisition_approval_steps s
 ON s.company_id=r.company_id AND s.requisition_id=r.id
WHERE r.company_id='$COMPANY_ID' AND r.id='$REQUEST_ID' AND s.id='$STEP_ID';
")"
if [[ "$RESULT" != "approved:approved:1" ]]; then
  echo "FAIL: expected approved:approved:1 after concurrent same-actor retry; got '$RESULT'."
  cat "$A_LOG" "$B_LOG"
  exit 1
fi

echo "PASS: session B was blocked behind the in-flight approval decision."
echo "PASS: same-actor/same-decision retry completed idempotently after session A committed."
echo "PASS: requisition and approval step are approved with exactly one immutable decision-history event."
