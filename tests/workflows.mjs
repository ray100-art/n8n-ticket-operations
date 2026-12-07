import assert from 'node:assert/strict';
import { readdirSync, readFileSync } from 'node:fs';

const root = new URL('../workflows/', import.meta.url);
const files = readdirSync(root).filter(name => name.endsWith('.json')).sort();
assert.equal(files.length, 5);
const routes = new Set();
for (const file of files) {
  const flow = JSON.parse(readFileSync(new URL(file, root), 'utf8'));
  const names = new Set(flow.nodes.map(node => node.name));
  assert.equal(names.size, flow.nodes.length);
  assert.equal(flow.active, false);
  const targets = new Set();
  for (const [source, ports] of Object.entries(flow.connections)) {
    assert.ok(names.has(source));
    for (const wire of ports.main.flat()) {
      assert.ok(names.has(wire.node));
      targets.add(wire.node);
    }
  }
  for (const node of flow.nodes) {
    assert.ok(!node.credentials);
    if (node.type.endsWith('.webhook')) {
      assert.equal(node.parameters.authentication, 'headerAuth');
      assert.ok(!routes.has(node.parameters.path));
      routes.add(node.parameters.path);
    }
    if (node.type.endsWith('.postgres')) {
      assert.ok(targets.has(node.name));
      assert.ok(!node.parameters.query.includes('{{'));
      if (node.parameters.query.includes('$1')) assert.ok(node.parameters.options.queryReplacement);
    }
  }
  console.log('Validated', file);
}
assert.equal(routes.size, 2);
