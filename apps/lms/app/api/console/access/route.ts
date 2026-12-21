import { createHmac, timingSafeEqual } from "node:crypto"
import { NextResponse } from "next/server"
import { createServiceRoleClient } from "@/lib/supabase/server"

// WAC-170: the Warwick Academy console tells this app who has access and with which role.
// Called by the console's server, never by a browser. The signature is
//   hex HMAC-SHA256 of "{X-Console-Timestamp}.{X-Console-Request-Id}.{body}" with CONSOLE_ACCESS_SECRET.
// Any 2xx answer means "accepted, do not send again".

export const runtime = "nodejs"

const MAX_AGE_SECONDS = 300
const ROLES = ["user", "instructor", "leadership", "admin"]

const refuse = (status: number, error: string) => NextResponse.json({ error }, { status })
const isText = (value: unknown): value is string =>
  typeof value === "string" && value.trim().length > 0 && value.length <= 320

export async function POST(request: Request) {
  const secret = process.env.CONSOLE_ACCESS_SECRET?.trim() ?? ""
  if (secret.length < 32) return refuse(503, "Console access is not set up")

  const raw = await request.text()
  const timestamp = request.headers.get("x-console-timestamp") ?? ""
  const requestId = request.headers.get("x-console-request-id") ?? ""
  const expected = createHmac("sha256", secret).update(`${timestamp}.${requestId}.${raw}`).digest()
  const supplied = Buffer.from(request.headers.get("x-console-signature") ?? "", "hex")
  if (supplied.length !== expected.length || !timingSafeEqual(supplied, expected)) {
    return refuse(401, "Invalid signature")
  }
  if (!/^\d+$/.test(timestamp) || Math.abs(Date.now() / 1000 - Number(timestamp)) > MAX_AGE_SECONDS) {
    return refuse(401, "Request is too old")
  }
  if (!/^[\w-]{16,64}$/.test(requestId)) return refuse(400, "Invalid request ID")

  let message: Record<string, unknown>
  try {
    message = JSON.parse(raw)
  } catch {
    return refuse(400, "Invalid JSON")
  }
  const { version, hasAccess, tenantId, objectId, email, name, role } = message ?? {}
  if (
    !Number.isSafeInteger(version) || typeof hasAccess !== "boolean" ||
    !isText(tenantId) || !isText(objectId) || !isText(email)
  ) {
    return refuse(400, "Invalid message")
  }
  if (hasAccess && !(isText(role) && ROLES.includes(role))) return refuse(400, "Unknown role")

  const { data: result, error } = await createServiceRoleClient().rpc("apply_console_access", {
    p_request_id: requestId,
    p_version: version,
    p_has_access: hasAccess,
    p_tenant_id: tenantId,
    p_object_id: objectId,
    p_email: email,
    p_name: isText(name) ? name : null,
    p_role: hasAccess ? role : null,
  })
  if (error) {
    console.error("Console access could not be saved:", error.code, error.message)
    return refuse(502, "Could not save the change")
  }
  if (result === "repeated") return refuse(409, "Request was already used")
  return NextResponse.json({ ok: true, result })
}
