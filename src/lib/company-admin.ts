import type { User } from "@supabase/supabase-js";
import { createClient as createServerClient } from "@/lib/supabase/server";
import { createServiceClient } from "@/lib/operator";

export type CompanyAdminAuth =
  | { error: string; status: number; user: null; adminCompanyIds: string[] }
  | { error: null; status: 200; user: User; adminCompanyIds: string[] };

/**
 * Verify the caller is a tenant admin.
 *
 * ORA-3356: admin rights are derived from the caller's **per-company**
 * `company_members.role` (owner/admin), NOT from the global
 * `user_profiles.role`. The old global-role check let an admin of company A
 * act on a user merely because they shared some *other* company B, even where
 * the caller was only a plain member of B.
 *
 * `adminCompanyIds` therefore contains only the companies where the caller is
 * owner/admin. Every route gates its mutation on the target being a member of
 * one of these, so the set is the caller's full admin reach.
 */
export async function requireCompanyAdmin(): Promise<CompanyAdminAuth> {
  const supabase = await createServerClient();
  const { data: { user } } = await supabase.auth.getUser();
  if (!user) {
    return { error: "Nicht authentifiziert", status: 401, user: null, adminCompanyIds: [] };
  }

  const service = createServiceClient();
  const { data: memberships } = await service
    .from("company_members")
    .select("company_id, role")
    .eq("user_id", user.id);

  const adminCompanyIds = (memberships ?? [])
    .filter((m) => m.role === "owner" || m.role === "admin")
    .map((m) => m.company_id as string);

  if (adminCompanyIds.length === 0) {
    return { error: "Kein Admin-Zugriff", status: 403, user: null, adminCompanyIds: [] };
  }

  return { error: null, status: 200, user, adminCompanyIds };
}

export async function logCompanyAuditAction(
  actorUserId: string,
  companyId: string,
  action: string,
  targetType: string,
  targetId: string,
  details?: Record<string, unknown>,
) {
  const service = createServiceClient();
  await service.from("company_audit_log").insert({
    actor_user_id: actorUserId,
    company_id: companyId,
    action,
    target_type: targetType,
    target_id: targetId,
    details: details || null,
  });
}

// Readable temp password: 6 blocks of 4 lowercase + digit chars separated by '-'.
// Avoids look-alike characters (0/O, 1/l/I) so it can be read aloud or typed.
//
// SCH-600 Phase-5: extended from 16 to 24 characters (31-char alphabet ->
// log2(31^24) ≈ 119 bits of entropy, up from ~79) and added rejection
// sampling so `b % 31` doesn't skew the distribution toward characters at
// the start of the alphabet. Admin temp passwords are a privilege-
// escalation target, so the extra entropy matters.
export function generateTempPassword(): string {
  const alphabet = "abcdefghjkmnpqrstuvwxyz23456789";
  const len = alphabet.length; // 31
  // Largest multiple of `len` that fits in a uint8 — byte values at or above
  // this cause modular bias, so we resample those.
  const threshold = Math.floor(256 / len) * len; // 248
  const out: string[] = [];
  const scratch = new Uint8Array(4);
  while (out.length < 24) {
    crypto.getRandomValues(scratch);
    for (const b of scratch) {
      if (b >= threshold) continue;
      out.push(alphabet[b % len]);
      if (out.length === 24) break;
    }
  }
  const blocks: string[] = [];
  for (let i = 0; i < 24; i += 4) blocks.push(out.slice(i, i + 4).join(""));
  return blocks.join("-");
}
