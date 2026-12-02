import { useCallback, useEffect, useState } from "react";
import { api } from "../api";

const fmt = (t) => (t ? new Date(t).toLocaleString() : "");

const TABS = {
  audit: {
    label: "Audit log",
    path: "/admin/audit-logs?limit=200",
    perm: "audit:read",
    cols: [
      ["Time", (r) => fmt(r.created_at)],
      ["User ID", (r) => r.user_id ?? "-"],
      ["Action", (r) => r.action],
      ["Entity", (r) => (r.entity_type ? `${r.entity_type}#${r.entity_id}` : "")],
      ["Details", (r) => JSON.stringify(r.details)],
      ["IP", (r) => r.ip_address],
    ],
  },
  logins: {
    label: "Login attempts",
    path: "/admin/login-attempts?limit=200",
    perm: "audit:read",
    cols: [
      ["Time", (r) => fmt(r.created_at)],
      ["Username", (r) => r.username_attempted],
      ["Result", (r) => (r.success ? "success" : `failed (${r.failure_reason})`)],
      ["IP", (r) => r.ip_address],
      ["User agent", (r) => r.user_agent],
    ],
  },
  sessions: {
    label: "Active sessions",
    path: "/admin/sessions",
    perm: "session:read_all",
    cols: [
      ["ID", (r) => r.id],
      ["User", (r) => r.username],
      ["Created", (r) => fmt(r.created_at)],
      ["Last seen", (r) => fmt(r.last_seen_at)],
      ["Expires", (r) => fmt(r.expires_at)],
      ["IP", (r) => r.ip_address],
    ],
  },
};

export default function Admin({ me }) {
  const tabs = Object.entries(TABS).filter(([, t]) => me.permissions.includes(t.perm));
  const [tab, setTab] = useState(tabs[0]?.[0]);
  const [rows, setRows] = useState([]);
  const [error, setError] = useState("");

  const load = useCallback(() => {
    if (!tab) return;
    setError("");
    api(TABS[tab].path).then(setRows).catch((e) => setError(e.message));
  }, [tab]);

  useEffect(() => { setRows([]); load(); }, [load]);

  async function revoke(id) {
    try {
      await api(`/admin/sessions/${id}`, { method: "DELETE" });
      load();
    } catch (e) {
      setError(e.message);
    }
  }

  if (!tab) return <div className="center muted">No admin permissions.</div>;
  const canRevoke = tab === "sessions" && me.permissions.includes("session:revoke");

  return (
    <div className="admin">
      <div className="tabs">
        {tabs.map(([key, t]) => (
          <button key={key} className={key === tab ? "active" : ""} onClick={() => setTab(key)}>{t.label}</button>
        ))}
        <button onClick={load}>Refresh</button>
      </div>
      {error && <div className="error">{error}</div>}
      <div className="table-wrap">
        <table>
          <thead>
            <tr>
              {TABS[tab].cols.map(([h]) => <th key={h}>{h}</th>)}
              {canRevoke && <th />}
            </tr>
          </thead>
          <tbody>
            {rows.map((r) => (
              <tr key={r.id}>
                {TABS[tab].cols.map(([h, f]) => <td key={h}>{f(r)}</td>)}
                {canRevoke && (
                  <td>{r.is_current ? <em>current</em> : <button onClick={() => revoke(r.id)}>Revoke</button>}</td>
                )}
              </tr>
            ))}
          </tbody>
        </table>
      </div>
    </div>
  );
}