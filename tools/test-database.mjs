// Runs the database test suite against a throwaway PostgreSQL cluster.
// Needs PostgreSQL 13+ binaries: found under Program Files on Windows, on PATH
// elsewhere, or in the directory named by PG_BIN.
import assert from 'node:assert/strict';
import { spawn, spawnSync } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { existsSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { setTimeout as sleep } from 'node:timers/promises';

const repo = fileURLToPath(new URL('../', import.meta.url));
const migrations = readdirSync(join(repo, 'db')).filter(f => /^\d+-.*\.sql$/.test(f)).sort().map(f => join('db', f));
const suites = ['tests/lifecycle.sql', 'tests/notifications.sql', 'tests/app-role.sql'];

function findBin() {
  if (process.env.PG_BIN) return process.env.PG_BIN;
  if (process.platform !== 'win32') return '';
  const root = join(process.env.ProgramFiles, 'PostgreSQL');
  const versions = existsSync(root) ? readdirSync(root).filter(v => /^\d+$/.test(v)).sort((a, b) => Number(b) - Number(a)) : [];
  if (!versions.length) throw Error('Install PostgreSQL 13+ or set PG_BIN to its binary directory.');
  return join(root, versions[0], 'bin');
}
const bin = findBin();
const exe = name => join(bin, name + (process.platform === 'win32' ? '.exe' : ''));
const parent = tmpdir();
const dir = mkdtempSync(join(parent, 'ticket-ops-'));
const port = process.env.TICKET_OPS_TEST_PORT || '55492';
const env = { ...process.env, PGUSER: 'ops', PGHOST: '127.0.0.1', PGPORT: port, PGDATABASE: 'postgres', PGPASSWORD: randomUUID() };
const opts = { cwd: dir, env, windowsHide: true };

function run(name, args, quiet = false) {
  const r = spawnSync(exe(name), args, { ...opts, encoding: 'utf8' });
  if (!quiet && r.stdout) process.stdout.write(r.stdout);
  if (r.status !== 0) throw Error(r.error?.message || r.stderr || name + ' failed');
  if (!quiet && r.stderr) process.stderr.write(r.stderr);
  return r.stdout;
}
function query(sql) {
  return new Promise((done, fail) => {
    const child = spawn(exe('psql'), ['-XAt', '-v', 'ON_ERROR_STOP=1', '-c', sql], opts);
    let out = '', err = '';
    child.stdout.on('data', d => out += d);
    child.stderr.on('data', d => err += d);
    child.on('error', fail);
    child.on('close', status => status === 0 ? done(out.trim()) : fail(Error(err)));
  });
}

let started = false;
try {
  writeFileSync(join(dir, 'pw'), env.PGPASSWORD, { mode: 0o600 });
  run('initdb', ['-D', 'data', '-U', 'ops', '--auth=scram-sha-256', '--pwfile=pw', '--locale=C', '--encoding=UTF8'], true);
  // Launch postgres directly: some Windows installations restrict pg_ctl start.
  const server = spawn(exe('postgres'), ['-D', 'data', '-h', '127.0.0.1', '-p', port], { ...opts, stdio: ['ignore', 'ignore', 'pipe'] });
  let errorLog = '';
  server.stderr.on('data', chunk => errorLog += chunk);
  server.on('error', err => errorLog += err.message);
  let ready = false;
  for (let i = 0; i < 60; i++) {
    if (server.exitCode !== null) break;
    const pidFile = join(dir, 'data', 'postmaster.pid');
    if (existsSync(pidFile) && Number(readFileSync(pidFile, 'utf8').split(/\r?\n/)[0]) === server.pid) {
      started = true;
      if (spawnSync(exe('pg_isready'), ['-q'], opts).status === 0) { ready = true; break; }
    }
    await sleep(200);
  }
  if (!ready) throw Error('Database startup failed. ' + errorLog);

  run('psql', ['-X', '-q', '-v', 'ON_ERROR_STOP=1', ...[...migrations, ...suites].flatMap(f => ['-f', join(repo, f)])]);

  const create = `SELECT desk.apply_event('{"event_id":"concurrent","ticket_key":"C-1","action":"create","category":"outage","affected_users":1,"subject":"Checkout"}')->>'replay';`;
  const replies = await Promise.all([query(create), query(create)]);
  assert.deepEqual(replies.sort(), ['false', 'true']);
  assert.equal(await query("SELECT count(*) FROM desk.outbox WHERE ticket_key='C-1'"), '1');
  console.log('Concurrent duplicate submissions produced one ticket and one notice.');
  console.log(`All database checks passed (${migrations.length} migrations, ${suites.length} suites).`);
} finally {
  if (started) run('pg_ctl', ['-D', 'data', '-m', 'fast', '-w', 'stop'], true);
  const target = resolve(dir);
  if (dirname(target) === resolve(parent) && !existsSync(join(target, 'data', 'postmaster.pid'))) rmSync(target, { recursive: true, force: true });
}
