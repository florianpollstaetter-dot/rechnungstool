-- ORA-3356 — Close cross-tenant privilege holes in the multi-tenancy RLS.
--
-- Found during the ORA-3355 read-only review. Four issues, all fixed here.
-- No existing user is locked out: every change only rejects access that the
-- user was never entitled to (a membership they don't hold, an elevated role
-- they granted themselves). Legitimate owners/admins keep full access.
--
--   1. KRITISCH — company_members_insert allowed `user_id = auth.uid()` with
--      no company/role restriction, so any logged-in user could insert
--      themselves (even as owner) into a known company id (vrthefans, lola,
--      55films). We now require the caller to already be owner/admin of that
--      company. The registration path (api/register-company) and the admin
--      create-user path both run with the service-role key and bypass RLS, so
--      they are unaffected.
--
--   2. HOCH — the ORA-3310 trigger only fired BEFORE UPDATE, so a user could
--      DELETE their own user_profiles row and re-INSERT it with role='admin'
--      or is_superadmin=true. The trigger now also fires BEFORE INSERT and
--      rejects elevated role/superadmin on a non-service INSERT.
--
--   3. MITTEL — tenant_isolation on quotes/invoices/products/customers only
--      checked the JWT company_id claim, never actual membership. A user
--      removed from a company kept access until their JWT expired. We now AND
--      in user_is_company_member(company_id).
--
-- Finding 4 (admin check keyed on global user_profiles.role instead of the
-- per-company company_members role) is fixed in application code
-- (src/lib/company-admin.ts), not here.

-- ---------------------------------------------------------------------------
-- Helper: is the current user an owner/admin of a given company?
-- SECURITY DEFINER so the membership lookup isn't itself subject to the
-- company_members RLS policies (avoids recursion in the INSERT policy below).
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.user_is_company_admin(p_company_id TEXT)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1 FROM company_members
    WHERE company_id = p_company_id
      AND user_id = (select auth.uid())
      AND role IN ('owner', 'admin')
  );
$$;

GRANT EXECUTE ON FUNCTION public.user_is_company_admin TO authenticated;

-- ---------------------------------------------------------------------------
-- 1. KRITISCH — company_members INSERT: only owners/admins of that company.
-- ---------------------------------------------------------------------------
DROP POLICY IF EXISTS "company_members_insert" ON public.company_members;
CREATE POLICY "company_members_insert" ON public.company_members
  FOR INSERT WITH CHECK (
    public.user_is_company_admin(company_id)
  );

-- ---------------------------------------------------------------------------
-- 2. HOCH — extend the ORA-3310 trigger to INSERT.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.ora3310_block_profile_privilege_escalation()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
  -- Trusted server-side roles (service-role key, DB owner) may set anything.
  IF current_user IN ('service_role', 'postgres', 'supabase_admin') THEN
    RETURN NEW;
  END IF;

  IF TG_OP = 'INSERT' THEN
    -- ORA-3356: a self-service INSERT (e.g. delete-then-recreate own profile)
    -- may not grant an elevated global role or superadmin. Closes the bypass
    -- left open because the original ORA-3310 trigger only fired on UPDATE.
    IF COALESCE(NEW.is_superadmin, false) = true
       OR NEW.role = 'admin' THEN
      RAISE EXCEPTION
        'ORA-3356: Anlegen eines Profils mit Rolle admin oder is_superadmin ist nur serverseitig erlaubt';
    END IF;
    RETURN NEW;
  END IF;

  -- UPDATE
  IF NEW.role IS DISTINCT FROM OLD.role
     OR NEW.is_superadmin IS DISTINCT FROM OLD.is_superadmin THEN
    RAISE EXCEPTION
      'ORA-3310: Ändern von role/is_superadmin durch den Nutzer selbst ist nicht erlaubt';
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS ora3310_block_profile_privilege_escalation ON public.user_profiles;
CREATE TRIGGER ora3310_block_profile_privilege_escalation
  BEFORE INSERT OR UPDATE ON public.user_profiles
  FOR EACH ROW
  EXECUTE FUNCTION public.ora3310_block_profile_privilege_escalation();

-- ---------------------------------------------------------------------------
-- 3. MITTEL — require actual membership on the four data tables, not just the
--    JWT claim. Each table already had a `tenant_isolation` FOR ALL policy;
--    we recreate it with an added user_is_company_member() check.
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  tbl TEXT;
BEGIN
  FOREACH tbl IN ARRAY ARRAY['customers', 'products', 'invoices', 'quotes'] LOOP
    IF EXISTS (
      SELECT 1 FROM pg_tables WHERE schemaname = 'public' AND tablename = tbl
    ) THEN
      EXECUTE format('DROP POLICY IF EXISTS "tenant_isolation" ON public.%I', tbl);
      EXECUTE format(
        'CREATE POLICY "tenant_isolation" ON public.%I
           FOR ALL
           USING (
             company_id = (select public.active_company_id())
             AND public.user_is_company_member(company_id)
           )
           WITH CHECK (
             company_id = (select public.active_company_id())
             AND public.user_is_company_member(company_id)
           )',
        tbl
      );
    END IF;
  END LOOP;
END $$;
