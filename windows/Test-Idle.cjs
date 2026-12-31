// Only consider work started by the current desktop session. Crashed clients
// can leave inProgress rows in the projection indefinitely.
const { DatabaseSync } = require('node:sqlite');
const path = require('node:path');
const started = Number(process.argv[2]);
if (!Number.isSafeInteger(started) || started <= 0) throw Error('Invalid session time');
const history = path.join(process.env.USERPROFILE, '.codex', 'thread_history_1.sqlite');
const db = new DatabaseSync(history, { readOnly: true, timeout: 1500 });
try {
  const busy = db.prepare(
    "SELECT 1 FROM thread_turns WHERE started_at >= ? AND status = 'inProgress' LIMIT 1"
  ).get(started);
  console.log(busy ? 'busy' : 'idle');
} finally {
  db.close();
}
