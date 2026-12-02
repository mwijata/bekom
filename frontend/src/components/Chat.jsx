import { useCallback, useEffect, useRef, useState } from "react";
import { api } from "../api";

const POLL_MS = 3000;

function conversationName(conv, me) {
  if (conv.title) return conv.title;
  const others = conv.members.filter((m) => m.id !== me.id);
  return others.map((m) => m.display_name).join(", ") || "(just you)";
}

function mergeMessages(prev, incoming) {
  const byId = new Map(prev.map((m) => [m.id, m]));
  incoming.forEach((m) => byId.set(m.id, m));
  return [...byId.values()].sort((a, b) => a.id - b.id);
}

export default function Chat({ me }) {
  const [conversations, setConversations] = useState([]);
  const [activeId, setActiveId] = useState(null);
  const [messages, setMessages] = useState([]);
  const [query, setQuery] = useState("");
  const [people, setPeople] = useState([]);
  const [draft, setDraft] = useState("");
  const [error, setError] = useState("");
  const lastIdRef = useRef(null);
  const bottomRef = useRef(null);

  const loadConversations = useCallback(() => {
    api("/conversations").then(setConversations).catch((e) => setError(e.message));
  }, []);

  useEffect(() => {
    loadConversations();
    const t = setInterval(loadConversations, POLL_MS * 2);
    return () => clearInterval(t);
  }, [loadConversations]);

  // Debounced user search; an empty query lists users so people can browse freely.
  useEffect(() => {
    const t = setTimeout(() => {
      api(`/users?q=${encodeURIComponent(query)}`).then(setPeople).catch((e) => setError(e.message));
    }, 250);
    return () => clearTimeout(t);
  }, [query]);

  // Poll messages of the active conversation.
  useEffect(() => {
    if (!activeId) return;
    let cancelled = false;
    setMessages([]);
    lastIdRef.current = null;

    const load = async () => {
      try {
        const after = lastIdRef.current;
        const batch = await api(`/conversations/${activeId}/messages${after ? `?after_id=${after}` : ""}`);
        if (cancelled || batch.length === 0) return;
        lastIdRef.current = Math.max(lastIdRef.current ?? 0, batch[batch.length - 1].id);
        setMessages((prev) => mergeMessages(prev, batch));
      } catch (e) {
        if (!cancelled) setError(e.message);
      }
    };

    load();
    const t = setInterval(load, POLL_MS);
    return () => { cancelled = true; clearInterval(t); };
  }, [activeId]);

  useEffect(() => {
    bottomRef.current?.scrollIntoView({ behavior: "smooth" });
  }, [messages.length]);

  async function startConversation(user) {
    try {
      const conv = await api("/conversations", { method: "POST", body: { member_ids: [user.id] } });
      setConversations((prev) => (prev.some((c) => c.id === conv.id) ? prev : [conv, ...prev]));
      setActiveId(conv.id);
      setQuery("");
    } catch (e) {
      setError(e.message);
    }
  }

  async function send(e) {
    e.preventDefault();
    const body = draft.trim();
    if (!body || !activeId) return;
    try {
      const msg = await api(`/conversations/${activeId}/messages`, { method: "POST", body: { body } });
      setDraft("");
      setMessages((prev) => mergeMessages(prev, [msg]));
    } catch (err) {
      setError(err.message);
    }
  }

  const active = conversations.find((c) => c.id === activeId);
  const memberName = (id) => active?.members.find((m) => m.id === id)?.display_name ?? "unknown";

  return (
    <div className="chat">
      <aside className="sidebar">
        <input placeholder="Search users…" value={query} onChange={(e) => setQuery(e.target.value)} />

        <div className="section-title">{query ? "Search results" : "People"}</div>
        <ul className="list">
          {people.map((u) => (
            <li key={u.id} onClick={() => startConversation(u)} title="Start conversation">
              <span>{u.display_name}</span>
              <small>@{u.username}</small>
            </li>
          ))}
          {people.length === 0 && <li className="muted">No users found</li>}
        </ul>

        <div className="section-title">Conversations</div>
        <ul className="list">
          {conversations.map((c) => (
            <li key={c.id} className={c.id === activeId ? "selected" : ""} onClick={() => setActiveId(c.id)}>
              <span>{conversationName(c, me)}</span>
              <small>{c.last_message ? c.last_message.body : "No messages yet"}</small>
            </li>
          ))}
          {conversations.length === 0 && <li className="muted">None yet. Pick someone above.</li>}
        </ul>
      </aside>

      <main className="pane">
        {error && <div className="error" onClick={() => setError("")}>{error} (click to dismiss)</div>}
        {!active ? (
          <div className="center muted">Select a person or a conversation</div>
        ) : (
          <>
            <div className="pane-header">{conversationName(active, me)}</div>
            <div className="messages">
              {messages.map((m) => (
                <div key={m.id} className={`msg ${m.sender_id === me.id ? "mine" : ""}`}>
                  {m.sender_id !== me.id && <div className="sender">{memberName(m.sender_id)}</div>}
                  <div className="body">{m.body}</div>
                  <div className="time">{new Date(m.created_at).toLocaleTimeString()}</div>
                </div>
              ))}
              <div ref={bottomRef} />
            </div>
            <form className="composer" onSubmit={send}>
              <input value={draft} onChange={(e) => setDraft(e.target.value)} placeholder="Type a message…" maxLength={4000} />
              <button className="primary" type="submit" disabled={!draft.trim()}>Send</button>
            </form>
          </>
        )}
      </main>
    </div>
  );
}