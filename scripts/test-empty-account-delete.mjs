// Optional integration check in a fresh in-memory PostgreSQL instance.
// See docs/ledger-editing.md. No credentials, project URL or live tables are used.
import { readFile } from "node:fs/promises"
import { pathToFileURL } from "node:url"
import { resolve } from "node:path"
import assert from "node:assert/strict"

const { PGlite } = await import(pathToFileURL(resolve(process.argv[2], "node_modules/@electric-sql/pglite/dist/index.js")))
const db = new PGlite()
try {
  const migration = await readFile(new URL("./enable-empty-account-delete.sql", import.meta.url), "utf8")
  await db.exec(`
    create role anon;
    create role authenticated;
    create role service_role bypassrls;
    create table public.accounts(id uuid primary key, name varchar(255), currency varchar(10));
    create table public.transactions(account_id uuid references public.accounts(id) on delete cascade);
    grant select,update,delete on public.accounts to service_role;
    grant select on public.transactions to service_role;
    insert into public.accounts values
      ('00000000-0000-4000-8000-000000000001','Used','USD'),
      ('00000000-0000-4000-8000-000000000002','Empty','CNY');
    insert into public.transactions select id from public.accounts where name='Used';
  `)
  await db.exec(migration)
  await db.exec(migration)
  for (const role of ['anon','authenticated','service_role']) {
    const res = await db.query("select has_function_privilege($1, 'public.finance_board_delete_empty_account(uuid,text,text)', 'execute') as enabled", [role])
    assert.equal(res.rows[0].enabled, role === 'service_role')
  }
  await db.exec("set role service_role")
  async function remove(n, name, currency) {
    const res = await db.query("select public.finance_board_delete_empty_account($1,$2,$3) as ok",
      ['00000000-0000-4000-8000-00000000000' + n, name, currency])
    return res.rows[0].ok
  }
  assert.equal(await remove(1, "Used", "USD"), false)
  assert.equal(await remove(2, "Renamed", "CNY"), false)
  assert.equal(await remove(2, "Empty", "EUR"), false)
  assert.equal(await remove(2, "Empty", "CNY"), true)
  assert.equal(await remove(2, "Empty", "CNY"), false)
  assert.equal((await db.query("select count(*)::int as n from public.transactions")).rows[0].n, 1)
  assert.deepEqual((await db.query("select name from public.accounts")).rows, [{name: "Used"}])
  console.log("PASS · roles, repeat installation, stale edits, linked and empty accounts, repeated delete, preserved history")
} finally {
  await db.close()
}
