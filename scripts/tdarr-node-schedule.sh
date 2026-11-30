#!/usr/bin/env bash
# Let a Tdarr node work only during some hours (default 00-08, the 2.0TD "valle" hours).
#
#   ./tdarr-node-schedule.sh work-vm-00              # work 00:00-08:00 only
#   ./tdarr-node-schedule.sh work-vm-00 22 7         # work 22:00-07:00 only
#   ./tdarr-node-schedule.sh work-vm-00 off          # back to all day (1 transcode, 1 health check)
#
# Node schedules have 24 hourly slots and no weekdays. The library schedule still applies
# on top. A running transcode finishes; the node just gets no new work outside the window.
set -euo pipefail
K="kubectl --context ${CTX:-lamg} -n piracy"
NODE="${1:?usage: $0 <k8s-node> [start end | off]}-pod"
START=${2:-0} END=${3:-8}
POD=$($K get pods -l app=tdarr -o jsonpath='{.items[0].metadata.name}')

$K exec -i "$POD" -c tdarr -- env NODE="$NODE" START="$START" END="$END" node - <<'JS'
const H = { 'Content-Type': 'application/json', 'x-api-key': process.env.apiKey };
const api = async (path, body) => {
  const r = await fetch('http://localhost:8265/api/v2/' + path,
    body ? { method: 'POST', headers: H, body: JSON.stringify({ data: body }) } : { headers: H });
  const t = await r.text();
  if (!r.ok) throw new Error(path + ' ' + r.status + ' ' + t);
  try { return JSON.parse(t); } catch { return t; }
};
const find = async () => Object.values(await api('get-nodes')).find(n => n.nodeName === process.env.NODE);
const limits = n => ({ healthcheckcpu: n, healthcheckgpu: 0, transcodecpu: n, transcodegpu: 0 });
const p = h => String(h % 24).padStart(2, '0');
(async () => {
  const node = await find();
  if (!node) throw new Error(process.env.NODE + ' is not registered');
  const off = process.env.START === 'off', s = +process.env.START, e = +process.env.END;
  if (!off && ![s, e].every(h => Number.isInteger(h) && h >= 0 && h <= 24)) throw new Error('hours must be 0-24');
  const open = h => off || (s < e ? h >= s && h < e : h >= s || h < e);
  const schedule = [...Array(24).keys()].map(h => ({ _id: p(h) + '-' + p(h + 1), ...limits(open(h) ? 1 : 0) }));
  console.log('before  scheduleEnabled=' + node.scheduleEnabled + ' limits=' + JSON.stringify(node.workerLimits));
  console.log('backup  ' + JSON.stringify(node.schedule));
  const now = new Date();
  await api('update-node', { nodeID: node._id, nodeUpdates: {
    schedule, scheduleEnabled: !off, workerLimits: limits(open(now.getHours()) ? 1 : 0) } });
  const a = await find();
  console.log('after   scheduleEnabled=' + a.scheduleEnabled + ' limits=' + JSON.stringify(a.workerLimits) + ' server time ' + now);
  console.log('open    ' + a.schedule.filter(x => x.transcodecpu > 0).map(x => x._id).join(' '));
})().catch(e => { console.error(e.message); process.exit(1); });
JS
