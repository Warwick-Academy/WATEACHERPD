const { test } = require("node:test")
const assert = require("node:assert/strict")
const fs = require("node:fs")
const path = require("node:path")
const { createHmac, randomUUID } = require("node:crypto")
const typescript = require("typescript")
const { NextRequest, NextResponse } = require("next/server")

const root = path.join(__dirname, "..")
function load(file, mocks) {
  const code = typescript.transpileModule(fs.readFileSync(path.join(root, file), "utf8"), {
    compilerOptions: { module: typescript.ModuleKind.CommonJS, target: typescript.ScriptTarget.ES2020 },
  }).outputText
  const loaded = { exports: {} }
  new Function("require", "module", "exports", code)((id) => id in mocks ? mocks[id] : require(id), loaded, loaded.exports)
  return loaded.exports
}

const shared = randomUUID() + randomUUID()
const person = { version: 5, hasAccess: true, tenantId: "t", objectId: "o", email: "a@example.test", name: "A", role: "leadership", department: null }

function endpoint(answer = { data: "applied", error: null }) {
  const calls = []
  const { POST } = load("app/api/console/access/route.ts", {
    "@/lib/supabase/server": { createServiceRoleClient: () => ({ rpc: async (name, args) => { calls.push({ name, args }); return answer } }) },
  })
  const send = (message, { key = shared, age = 0, tamper = (b) => b, unsigned = false } = {}) => {
    const body = typeof message === "string" ? message : JSON.stringify(message)
    const timestamp = String(Math.floor(Date.now() / 1000) - age)
    const id = randomUUID().replaceAll("-", "")
    const signature = createHmac("sha256", key).update(`${timestamp}.${id}.${body}`).digest("hex")
    return POST(new Request("https://app.example.test/api/console/access", {
      method: "POST", body: tamper(body),
      headers: unsigned ? {} : { "X-Console-Timestamp": timestamp, "X-Console-Request-Id": id, "X-Console-Signature": signature },
    }))
  }
  return { send, calls }
}

test("console messages: only signed, fresh and valid ones reach the database", async () => {
  process.env.CONSOLE_ACCESS_SECRET = shared
  const { send, calls } = endpoint()
  assert.equal((await send(person)).status, 200)
  assert.equal(calls[0].name, "apply_console_access")
  assert.equal(calls[0].args.p_role, "leadership")
  assert.equal((await send({ ...person, hasAccess: false, role: null })).status, 200)
  assert.equal(calls[1].args.p_role, null)

  assert.equal((await send(person, { key: "x".repeat(40) })).status, 401)
  assert.equal((await send(person, { unsigned: true })).status, 401)
  assert.equal((await send(person, { tamper: (b) => b.replace("leadership", "admin") })).status, 401)
  assert.equal((await send(person, { age: 600 })).status, 401)
  for (const change of [{ role: "owner" }, { role: null }, { version: "a" }, { hasAccess: "yes" }, { objectId: "" }, { email: null }]) {
    assert.equal((await send({ ...person, ...change })).status, 400, JSON.stringify(change))
  }
  assert.equal((await send("null")).status, 400)
  assert.equal(calls.length, 2)

  process.env.CONSOLE_ACCESS_SECRET = "short"
  assert.equal((await send(person, { key: "short" })).status, 503)
})

test("console messages: a used number and a database fault are not accepted", async () => {
  process.env.CONSOLE_ACCESS_SECRET = shared
  assert.equal((await endpoint({ data: "repeated", error: null }).send(person)).status, 409)
  assert.equal((await endpoint({ data: null, error: { code: "x", message: "down" } }).send(person)).status, 502)
})

function app({ user = { id: "u" }, profile = { data: { user_type: "user", is_active: true }, error: null } } = {}) {
  process.env.NEXT_PUBLIC_SUPABASE_URL = "https://database.example.test"
  process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY = "anon"
  const state = { signedOut: 0, checked: 0 }
  const session = load("lib/supabase/middleware.ts", {
    "@/lib/console-access": load("lib/console-access.ts", {}),
    "@/lib/supabase/server": { createServiceRoleClient: () => { throw new Error("no key") } },
    "@supabase/ssr": {
      createServerClient: (_url, _key, { cookies }) => ({
        auth: {
          getUser: async () => { state.checked++; return { data: { user } } },
          signOut: async () => { state.signedOut++; cookies.setAll([{ name: "sb-x-auth-token", value: "", options: { maxAge: 0 } }]) },
        },
        from: () => ({ select: () => ({ eq: () => ({ single: async () => profile }) }) }),
      }),
    },
  })
  const { middleware } = load("middleware.ts", { "@/lib/supabase/middleware": session, "next/server": { NextResponse } })
  const visit = (url, cookie = "sb-x-auth-token=1") =>
    middleware(new NextRequest(`https://app.example.test${url}`, { headers: cookie ? { cookie } : {} }))
  return { visit, state }
}
const target = (response) => response.headers.get("location")?.replace("https://app.example.test", "")
const blocked = [
  { data: null, error: { message: "app_access_denied", code: "PT403" } },
  { data: { user_type: "admin", is_active: false }, error: null },
]

test("a person without access is signed out of pages and refused by the API", async () => {
  for (const profile of blocked) {
    const { visit, state } = app({ profile })
    const page = await visit("/pd")
    assert.equal(target(page), "/auth/learner/login?error=access")
    assert.match(page.headers.get("set-cookie"), /sb-x-auth-token=;/)
    assert.equal(state.signedOut, 1)
    const api = await visit("/api/admin/stats")
    assert.equal(api.status, 403)
    assert.ok(api.headers.get("access-control-allow-origin"))
  }
})

test("people with access, and requests without a session, go through", async () => {
  const { visit, state } = app()
  assert.equal((await visit("/pd")).status, 200)
  assert.equal((await visit("/api/courses")).status, 200)
  assert.equal(target(await visit("/admin/courses")), "/pd")
  assert.equal(target(await visit("/auth/learner/login")), "/pd")
  assert.equal(target(await visit("/auth/admin/login")), "/pd")
  const before = state.checked
  assert.equal((await visit("/api/payments/webhook/stripe", null)).status, 200)
  assert.equal((await visit("/api/console/access")).status, 200)
  assert.equal((await visit("/api/auth/logout")).status, 200)
  assert.equal(state.checked, before)
})

test("signed-out visitors always go to the Microsoft page; the emergency page still opens", async () => {
  const { visit } = app({ user: null })
  assert.equal(target(await visit("/admin/courses", null)), "/auth/learner/login")
  assert.equal(target(await visit("/pd", null)), "/auth/learner/login")
  assert.equal((await visit("/auth/admin/login", null)).status, 200)
})
