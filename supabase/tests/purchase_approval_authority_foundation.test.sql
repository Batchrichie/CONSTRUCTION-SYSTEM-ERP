BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SELECT extensions.plan(16);

SELECT extensions.ok(to_regclass('public.purchase_approval_rules') IS NOT NULL,'approval rules table exists');
SELECT extensions.ok(to_regclass('public.purchase_approval_delegations') IS NOT NULL,'approval delegations table exists');
SELECT extensions.ok(to_regclass('public.purchase_requisition_approval_steps') IS NOT NULL,'requisition approval steps table exists');

SELECT extensions.ok((SELECT relrowsecurity FROM pg_class WHERE oid='public.purchase_approval_rules'::regclass),'approval rules RLS is enabled');
SELECT extensions.ok((SELECT relrowsecurity FROM pg_class WHERE oid='public.purchase_approval_delegations'::regclass),'approval delegations RLS is enabled');
SELECT extensions.ok((SELECT relrowsecurity FROM pg_class WHERE oid='public.purchase_requisition_approval_steps'::regclass),'approval steps RLS is enabled');

SELECT extensions.ok(EXISTS(SELECT 1 FROM pg_policies WHERE schemaname='public' AND tablename='purchase_approval_rules' AND policyname='purchase_approval_rules_read'),'approval rules have an explicit read policy');
SELECT extensions.ok(EXISTS(SELECT 1 FROM pg_policies WHERE schemaname='public' AND tablename='purchase_approval_delegations' AND policyname='purchase_approval_delegations_read'),'delegations have an explicit scoped read policy');
SELECT extensions.ok(EXISTS(SELECT 1 FROM pg_policies WHERE schemaname='public' AND tablename='purchase_requisition_approval_steps' AND policyname='purchase_requisition_approval_steps_read'),'approval steps have an explicit read policy');

SELECT extensions.ok(EXISTS(SELECT 1 FROM public.permissions WHERE code='procurement.approval.configure'),'approval configuration permission is seeded');
SELECT extensions.ok(EXISTS(SELECT 1 FROM public.permissions WHERE code='procurement.approval.delegate'),'delegation permission is seeded');

SELECT extensions.ok(NOT has_table_privilege('authenticated','public.purchase_approval_rules','INSERT'),'authenticated users cannot directly insert approval rules');
SELECT extensions.ok(NOT has_table_privilege('authenticated','public.purchase_approval_delegations','INSERT'),'authenticated users cannot directly insert delegations');
SELECT extensions.ok(NOT has_table_privilege('authenticated','public.purchase_requisition_approval_steps','UPDATE'),'authenticated users cannot directly alter approval decisions');

SELECT extensions.ok(EXISTS(
  SELECT 1 FROM public.role_permissions rp
  JOIN public.roles r ON r.id=rp.role_id
  JOIN public.permissions p ON p.id=rp.permission_id
  WHERE r.code='owner' AND p.code='procurement.approval.configure'
),'company owners receive approval configuration permission');

SELECT extensions.ok(NOT EXISTS(
  SELECT 1 FROM public.role_permissions rp
  JOIN public.roles r ON r.id=rp.role_id
  JOIN public.permissions p ON p.id=rp.permission_id
  WHERE r.code='site_supervisor' AND p.code IN ('procurement.approval.configure','procurement.approval.delegate')
),'site supervisors cannot configure approval policy or delegation');

SELECT * FROM extensions.finish();
ROLLBACK;
