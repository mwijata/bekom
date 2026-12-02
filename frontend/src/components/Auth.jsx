import { useState } from "react";
import { api } from "../api";

export default function Auth({ onLogin }) {
  const [mode, setMode] = useState("login");
  const [form, setForm] = useState({ username: "", display_name: "", password: "" });
  const [error, setError] = useState("");
  const [busy, setBusy] = useState(false);

  const update = (key) => (e) => setForm({ ...form, [key]: e.target.value });

  async function submit(e) {
    e.preventDefault();
    setError("");
    setBusy(true);
    try {
      if (mode === "register") {
        await api("/auth/register", {
          method: "POST",
          body: { username: form.username, display_name: form.display_name || null, password: form.password },
        });
      }
      const res = await api("/auth/login", {
        method: "POST",
        body: { username: form.username, password: form.password },
      });
      onLogin(res.access_token, res.user);
    } catch (err) {
      setError(err.message);
    } finally {
      setBusy(false);
    }
  }

  return (
    <div className="auth">
      <h1>bekom</h1>
      <p className="muted">{mode === "login" ? "Sign in to continue" : "Create an account"}</p>
      <form onSubmit={submit}>
        <input placeholder="Username" value={form.username} onChange={update("username")} autoComplete="username" required />
        {mode === "register" && (
          <input placeholder="Display name (optional)" value={form.display_name} onChange={update("display_name")} />
        )}
        <input
          type="password"
          placeholder="Password"
          value={form.password}
          onChange={update("password")}
          autoComplete={mode === "login" ? "current-password" : "new-password"}
          required
        />
        {mode === "register" && (
          <small className="muted">Username: 3–32 chars (letters, digits, . _ -). Password: at least 8 chars.</small>
        )}
        {error && <div className="error">{error}</div>}
        <button className="primary" disabled={busy}>
          {busy ? "Please wait…" : mode === "login" ? "Log in" : "Register"}
        </button>
      </form>
      <p>
        {mode === "login" ? "No account? " : "Already registered? "}
        <button className="link" onClick={() => { setMode(mode === "login" ? "register" : "login"); setError(""); }}>
          {mode === "login" ? "Register" : "Log in"}
        </button>
      </p>
    </div>
  );
}