import { useEffect, useState } from "react";
import { api, getToken, setToken } from "./api";
import Auth from "./components/Auth";
import Chat from "./components/Chat";
import Admin from "./components/Admin";

export default function App() {
  const [me, setMe] = useState(null);
  const [loading, setLoading] = useState(!!getToken());
  const [view, setView] = useState("chat");

  useEffect(() => {
    if (!getToken()) return;
    api("/auth/me")
      .then(setMe)
      .catch(() => setToken(null))
      .finally(() => setLoading(false));
  }, []);

  useEffect(() => {
    const onUnauthorized = () => { setToken(null); setMe(null); };
    window.addEventListener("bekom:unauthorized", onUnauthorized);
    return () => window.removeEventListener("bekom:unauthorized", onUnauthorized);
  }, []);

  async function logout() {
    try { await api("/auth/logout", { method: "POST" }); } catch { /* ignore */ }
    setToken(null);
    setMe(null);
    setView("chat");
  }

  if (loading) return <div className="center muted">Loading…</div>;
  if (!me) return <Auth onLogin={(token, user) => { setToken(token); setMe(user); }} />;

  const isAdmin = me.permissions.includes("audit:read") || me.permissions.includes("session:read_all");

  return (
    <div className="app">
      <header className="topbar">
        <strong className="brand">bekom</strong>
        <nav>
          <button className={view === "chat" ? "active" : ""} onClick={() => setView("chat")}>Messages</button>
          {isAdmin && (
            <button className={view === "admin" ? "active" : ""} onClick={() => setView("admin")}>Admin</button>
          )}
        </nav>
        <span>{me.display_name} (@{me.username})</span>
        <button onClick={logout}>Log out</button>
      </header>
      {view === "admin" && isAdmin ? <Admin me={me} /> : <Chat me={me} />}
    </div>
  );
}