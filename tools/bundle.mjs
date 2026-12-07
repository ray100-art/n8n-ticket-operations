// Build one canvas for learners who want to import all five flows at once.
import { readFileSync, readdirSync, writeFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { createHash } from 'node:crypto';
const folder = new URL('../workflows/', import.meta.url);
const merged = { name: 'Ticket Operations Lab', nodes: [], connections: {}, active: false, pinData: {}, settings: { executionOrder: 'v1', timezone: 'UTC' } };
const files = readdirSync(folder).filter(name => name.endsWith('.json')).sort();
for (const [row, file] of files.entries()) {
  const flow = JSON.parse(readFileSync(new URL(file, folder), 'utf8'));
  const tag = flow.name.split(' | ')[1];
  const label = value => value === 'Run manually' ? 'Run maintenance and report' : tag + ' · ' + value;
  for (const node of flow.nodes) {
    if (node.type.endsWith('.manualTrigger') && merged.nodes.some(n => n.type === node.type)) continue;
    const id = createHash('sha256').update(file + node.id).digest('hex').slice(0,32);
    merged.nodes.push({ ...node, name: label(node.name), id: [id.slice(0,8), id.slice(8,12), id.slice(12,16), id.slice(16,20), id.slice(20)].join('-'), position: [node.position[0], node.position[1] + row * 650] });
  }
  for (const [source, wire] of Object.entries(flow.connections)) {
    const ports = (merged.connections[label(source)] ??= { main: [] }).main;
    wire.main.forEach((port,index) => (ports[index] ??= []).push(...port.map(edge => ({ ...edge, node: label(edge.node) }))));
  }
}
const file = resolve(process.argv[2] ?? 'ticket-operations.json');
writeFileSync(file, JSON.stringify(merged, null, 2) + '\n');
console.log(file, merged.nodes.length + ' nodes');
