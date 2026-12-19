// Relay 只存最少的数据：Agent 公钥、设备令牌哈希、APNs 令牌。没有任何对话内容。
import Database from 'better-sqlite3'
import path from 'node:path'
import fs from 'node:fs'

const DATA_DIR = process.env.DATA_DIR || path.resolve('data')
fs.mkdirSync(DATA_DIR, { recursive: true })

export const db = new Database(path.join(DATA_DIR, 'relay.db'))
db.pragma('journal_mode = WAL')
db.pragma('foreign_keys = ON')

db.exec(`
CREATE TABLE IF NOT EXISTS agents (
  id          TEXT PRIMARY KEY,
  pub         TEXT NOT NULL,
  version     TEXT,
  created_at  INTEGER NOT NULL,
  seen_at     INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS devices (
  id          TEXT NOT NULL,
  agent_id    TEXT NOT NULL REFERENCES agents(id) ON DELETE CASCADE,
  token_hash  TEXT NOT NULL UNIQUE,
  apns_token  TEXT,
  apns_env    TEXT,
  created_at  INTEGER NOT NULL,
  seen_at     INTEGER NOT NULL,
  PRIMARY KEY (agent_id, id)
);
CREATE INDEX IF NOT EXISTS devices_apns ON devices(apns_token);
`)

export interface DeviceRow {
  id: string
  agent_id: string
  token_hash: string
  apns_token: string | null
  apns_env: 'production' | 'sandbox' | null
}

const q = {
  agent: db.prepare<[string], { id: string; pub: string }>('SELECT id, pub FROM agents WHERE id = ?'),
  upsertAgent: db.prepare(`INSERT INTO agents (id, pub, version, created_at, seen_at) VALUES (@id, @pub, @version, @now, @now)
    ON CONFLICT(id) DO UPDATE SET version = @version, seen_at = @now`),
  deviceByToken: db.prepare<[string], DeviceRow>('SELECT * FROM devices WHERE token_hash = ?'),
  device: db.prepare<[string, string], DeviceRow>('SELECT * FROM devices WHERE agent_id = ? AND id = ?'),
  addDevice: db.prepare(`INSERT INTO devices (id, agent_id, token_hash, created_at, seen_at) VALUES (@id, @agent, @hash, @now, @now)
    ON CONFLICT(agent_id, id) DO UPDATE SET token_hash = @hash, seen_at = @now`),
  removeDevice: db.prepare('DELETE FROM devices WHERE agent_id = ? AND id = ?'),
  listDevices: db.prepare<[string], { id: string }>('SELECT id FROM devices WHERE agent_id = ?'),
  touchDevice: db.prepare('UPDATE devices SET seen_at = ? WHERE agent_id = ? AND id = ?'),
  setApns: db.prepare('UPDATE devices SET apns_token = ?, apns_env = ? WHERE agent_id = ? AND id = ?'),
  // 同一台手机对同一台 Mac 重新配对后，旧配对记录还带着同一个 APNs 令牌，会收到两条推送：清掉旧的。
  // 一台手机配了多台 Mac 时令牌相同但 agent 不同，属正常，不动
  clearApns: db.prepare('UPDATE devices SET apns_token = NULL WHERE apns_token = ? AND agent_id = ? AND id != ?'),
  dropApns: db.prepare('UPDATE devices SET apns_token = NULL WHERE apns_token = ?'),
}

export const store = {
  agent: (id: string) => q.agent.get(id),
  upsertAgent: (id: string, pub: string, version: string) => q.upsertAgent.run({ id, pub, version, now: Date.now() }),
  deviceByToken: (hash: string) => q.deviceByToken.get(hash),
  device: (agentId: string, id: string) => q.device.get(agentId, id),
  addDevice: (agentId: string, id: string, hash: string) => q.addDevice.run({ id, agent: agentId, hash, now: Date.now() }),
  removeDevice: (agentId: string, id: string) => q.removeDevice.run(agentId, id).changes > 0,
  deviceIds: (agentId: string) => q.listDevices.all(agentId).map((r) => r.id),
  touchDevice: (agentId: string, id: string) => q.touchDevice.run(Date.now(), agentId, id),
  setApns: (agentId: string, id: string, token: string, env: string) => {
    db.transaction(() => {
      q.clearApns.run(token, agentId, id)
      q.setApns.run(token, env, agentId, id)
    })()
  },
  /** APNs 回 410 / BadDeviceToken：令牌作废，所有记录里一起清掉 */
  dropApns: (token: string) => q.dropApns.run(token),
}
