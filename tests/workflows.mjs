// Static checks for the n8n workflow exports. Run: npm test
import assert from 'node:assert/strict';
import { readdirSync, readFileSync } from 'node:fs';

const root = new URL('../workflows/', import.meta.url);
const files = readdirSync(root).filter(name => name.endsWith('.json')).sort();
assert.equal(files.length, 5, 'expected five workflow files');

const triggers = new Set(['n8n-nodes-base.webhook', 'n8n-nodes-base.scheduleTrigger', 'n8n-nodes-base.manualTrigger']);
const placeholders = query => Math.max(0, ...[...query.matchAll(/\$(\d+)/g)].map(m => Number(m[1])));
function arrayLength(expression) {
  const inner = expression.match(/^=\{\{\s*\[(.*)\]\s*\}\}$/s)?.[1];
  assert.ok(inner !== undefined, 'queryReplacement must be an array expression: ' + expression);
  let depth = 0, count = inner.trim() ? 1 : 0, quote = '';
  for (const ch of inner) {
    if (quote) { if (ch === quote) quote = ''; continue; }
    if (`'"\``.includes(ch)) quote = ch;
    else if ('([{'.includes(ch)) depth++;
    else if (')]}'.includes(ch)) depth--;
    else if (ch === ',' && depth === 0) count++;
  }
  return count;
}

const routes = new Set();
const names = new Set();
for (const file of files) {
  const flow = JSON.parse(readFileSync(new URL(file, root), 'utf8'));
  assert.ok(flow.name.startsWith('Ticket Operations · '), `${file}: workflow name`);
  assert.ok(!names.has(flow.name), `${file}: duplicate workflow name`);
  names.add(flow.name);
  assert.equal(flow.active, false, `${file}: export inactive`);
  assert.deepEqual(flow.pinData ?? {}, {}, `${file}: no pinned data`);
  assert.equal(flow.settings?.timezone, 'UTC', `${file}: UTC schedule`);

  const byName = new Map(flow.nodes.map(node => [node.name, node]));
  assert.equal(byName.size, flow.nodes.length, `${file}: node names unique`);
  assert.equal(new Set(flow.nodes.map(n => n.id)).size, flow.nodes.length, `${file}: node ids unique`);

  const inbound = new Set();
  for (const [source, ports] of Object.entries(flow.connections)) {
    assert.ok(byName.has(source), `${file}: unknown source ${source}`);
    for (const wire of ports.main.flat()) {
      assert.ok(byName.has(wire.node), `${file}: unknown target ${wire.node}`);
      inbound.add(wire.node);
    }
  }

  for (const node of flow.nodes) {
    const where = `${file} › ${node.name}`;
    assert.ok(!node.credentials, `${where}: credentials must not be exported`);
    if (node.type === 'n8n-nodes-base.stickyNote') continue;
    if (triggers.has(node.type)) assert.ok(flow.connections[node.name], `${where}: trigger is wired`);
    else assert.ok(inbound.has(node.name), `${where}: node is reachable`);

    if (node.type === 'n8n-nodes-base.webhook') {
      assert.equal(node.parameters.authentication, 'headerAuth', `${where}: header auth`);
      assert.equal(node.parameters.responseMode, 'responseNode', `${where}: explicit response`);
      assert.ok(!routes.has(node.parameters.path), `${where}: unique path`);
      routes.add(node.parameters.path);
      const [next] = flow.connections[node.name].main[0];
      const store = byName.get(next.node);
      assert.equal(store.onError, 'continueErrorOutput', `${where}: database errors get a response`);
      assert.equal(flow.connections[store.name].main[1]?.[0] && byName.get(flow.connections[store.name].main[1][0].node).type,
        'n8n-nodes-base.respondToWebhook', `${where}: error output answers the caller`);
    }
    if (node.type === 'n8n-nodes-base.postgres') {
      const { query, options } = node.parameters;
      assert.equal(node.parameters.operation, 'executeQuery', where);
      assert.ok(!query.includes('{{'), `${where}: values must be query parameters, not inline expressions`);
      const used = placeholders(query);
      if (used) assert.equal(arrayLength(options.queryReplacement), used, `${where}: one value per placeholder`);
      else assert.ok(!options.queryReplacement, `${where}: unused replacement`);
    }
    if (node.type === 'n8n-nodes-base.httpRequest') {
      assert.ok(node.parameters.options?.timeout, `${where}: request timeout`);
    }
  }
  if (flow.nodes.some(n => n.type === 'n8n-nodes-base.scheduleTrigger'))
    assert.ok(flow.nodes.some(n => n.type === 'n8n-nodes-base.manualTrigger'), `${file}: scheduled flows can be run on demand`);
  console.log('ok', file);
}
assert.equal(routes.size, 2, 'intake and agent webhooks');
console.log('All workflow checks passed.');
