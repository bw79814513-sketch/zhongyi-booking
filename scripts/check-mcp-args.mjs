import fs from 'node:fs'
const sql = fs.readFileSync(new URL('../supabase/migrations/0001_init.sql', import.meta.url), 'utf8')
const sigs = {}
for (const m of sql.matchAll(/create function (mcp_\w+)\(([^)]*)\)/g)) sigs[m[1]] = [...m[2].matchAll(/(p_\w+)/g)].map((x) => x[1])
const src = fs.readFileSync(new URL('../api/mcp.js', import.meta.url), 'utf8')
globalThis.fetch = async (url, init) => { last = { fn: url.split('/rpc/')[1], keys: Object.keys(JSON.parse(init.body)) }; return new Response('{}') }
let last
const { default: handler } = await import(new URL('../api/mcp.js', import.meta.url))
const list = await (await handler(new Request('https://x', { method: 'POST', body: JSON.stringify({ id: 1, method: 'tools/list' }) }))).json()
let bad = 0
for (const t of list.result.tools) {
  const args = Object.fromEntries(Object.keys(t.inputSchema.properties || {}).map((k) => [k, k === 'approve' ? true : 'x']))
  await handler(new Request('https://x', { method: 'POST', headers: { authorization: 'Bearer k' }, body: JSON.stringify({ id: 1, method: 'tools/call', params: { name: t.name, arguments: args } }) }))
  const want = sigs[last.fn]
  const ok = want && want.length === last.keys.length && want.every((p) => last.keys.includes(p))
  if (!ok) { bad++; console.log('MISMATCH', t.name, last.fn, 'sent', last.keys, 'db', want) }
}
console.log(bad ? `${bad} mismatches` : `all ${list.result.tools.length} tools match their db function signatures`)
