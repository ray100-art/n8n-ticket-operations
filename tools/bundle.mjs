// Combines the five workflows into one importable canvas.
// Usage: node tools/bundle.mjs [output-file]   (default dist/ticket-operations.json)
import { mkdirSync, readFileSync, readdirSync, writeFileSync } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { createHash } from 'node:crypto';

const folder = new URL('../workflows/', import.meta.url);
const files = readdirSync(folder).filter(name => name.endsWith('.json')).sort();
const first = JSON.parse(readFileSync(new URL(files[0], folder), 'utf8'));
const merged = { name: 'Ticket Operations', nodes: [], connections: {}, active: false, pinData: {}, settings: first.settings, tags: [] };
const sharedTrigger = 'Run maintenance now';

for (const [row, file] of files.entries()) {
  const flow = JSON.parse(readFileSync(new URL(file, folder), 'utf8'));
  const section = flow.name.split(' · ')[1];
  const manual = new Set(flow.nodes.filter(n => n.type === 'n8n-nodes-base.manualTrigger').map(n => n.name));
  const label = name => manual.has(name) ? sharedTrigger : `${section} · ${name}`;
  for (const node of flow.nodes) {
    if (manual.has(node.name) && merged.nodes.some(n => n.name === sharedTrigger)) continue;
    const h = createHash('sha256').update(file + node.id).digest('hex');
    const id = [h.slice(0, 8), h.slice(8, 12), h.slice(12, 16), h.slice(16, 20), h.slice(20, 32)].join('-');
    const extra = node.webhookId ? { webhookId: node.webhookId } : {};
    merged.nodes.push({ ...node, ...extra, id, name: label(node.name), position: [node.position[0], node.position[1] + row * 700] });
  }
  for (const [source, wire] of Object.entries(flow.connections)) {
    const ports = (merged.connections[label(source)] ??= { main: [] }).main;
    wire.main.forEach((port, index) => {
      while (ports.length <= index) ports.push([]);
      ports[index].push(...port.map(edge => ({ ...edge, node: label(edge.node) })));
    });
  }
}
// Expressions that reference another node by name must follow the renamed node.
for (const node of merged.nodes) {
  const section = node.name.split(' · ')[0];
  node.parameters = JSON.parse(JSON.stringify(node.parameters).replace(/\$\('([^']+)'\)/g, (m, ref) => `$('${section} · ${ref}')`));
}
const out = resolve(process.argv[2] ?? 'dist/ticket-operations.json');
mkdirSync(dirname(out), { recursive: true });
writeFileSync(out, JSON.stringify(merged, null, 2) + '\n');
console.log(`${out}: ${merged.nodes.length} nodes`);
