import type { SupabaseClient } from "@supabase/supabase-js"

/** True when the database refused the call because this person has no access (see 20261221_console_access.sql). */
export function isAccessDenied(error: { message?: string } | null | undefined) {
  return error?.message === "app_access_denied"
}

/** Is this new email decided in the console? Then an account must not be made here. */
export async function isManagedInConsole(service: SupabaseClient, email: string) {
  const [settings, person] = await Promise.all([
    service.from("console_access_settings").select("required").maybeSingle(),
    service.from("console_access").select("email").eq("email", email.trim().toLowerCase()).limit(1),
  ])
  if (settings.error) throw settings.error
  if (person.error) throw person.error
  return Boolean(settings.data?.required) || person.data.length > 0
}

export const MANAGED_IN_CONSOLE = "Managed in the Warwick Academy console, under App access"
