-- Security hardening: private lifecycle context must also have RLS enabled.
-- Access remains revoked from application roles; RLS is defense in depth.
ALTER TABLE private.supplier_payment_lifecycle_context
  ENABLE ROW LEVEL SECURITY;
