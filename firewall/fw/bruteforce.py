"""Sliding-window brute-force detection for the login endpoint (detection only)."""
from collections import defaultdict, deque
from dataclasses import dataclass


@dataclass
class Thresholds:
    window_s: float        # sliding window length
    per_ip: int            # failures from one source IP
    per_account: int       # failures against one username (from any IPs)
    spray_accounts: int    # distinct usernames failed from one IP
    cooldown_s: float      # min seconds between repeated alerts of the same kind/key


class BruteForceDetector:
    def __init__(self, t: Thresholds):
        self.t = t
        self._ip_failures: dict[str, deque] = defaultdict(deque)       # ip -> (ts, username)
        self._account_failures: dict[str, deque] = defaultdict(deque)  # username -> (ts, ip)
        self._last_alert: dict[tuple, float] = {}

    def _prune(self, dq: deque, now: float) -> None:
        cutoff = now - self.t.window_s
        while dq and dq[0][0] < cutoff:
            dq.popleft()

    def _alert(self, kind: str, key: str, now: float, **fields) -> dict | None:
        last = self._last_alert.get((kind, key))
        if last is not None and now - last < self.t.cooldown_s:
            return None
        self._last_alert[(kind, key)] = now
        return {"kind": kind, **fields}

    def record_failure(self, ip: str, username: str, now: float) -> list[dict]:
        ip_q = self._ip_failures[ip]
        ip_q.append((now, username))
        self._prune(ip_q, now)
        acc_q = self._account_failures[username]
        acc_q.append((now, ip))
        self._prune(acc_q, now)

        window = int(self.t.window_s)
        alerts = []

        if len(ip_q) >= self.t.per_ip:
            alerts.append(self._alert(
                "brute_force_source", ip, now, severity="high",
                failures=len(ip_q), window_seconds=window,
                accounts_targeted=len({u for _, u in ip_q})))

        if len(acc_q) >= self.t.per_account:
            sources = {s for _, s in acc_q}
            kind = "distributed_brute_force" if len(sources) > 1 else "brute_force_account"
            alerts.append(self._alert(
                kind, username, now, severity="high", target_username=username,
                failures=len(acc_q), window_seconds=window, source_ips=sorted(sources)[:20]))

        accounts = {u for _, u in ip_q}
        if len(accounts) >= self.t.spray_accounts:
            alerts.append(self._alert(
                "password_spraying", ip, now, severity="high",
                accounts_targeted=len(accounts), sample_accounts=sorted(accounts)[:10],
                window_seconds=window))

        return [a for a in alerts if a]

    def record_success(self, ip: str, username: str, now: float) -> list[dict]:
        acc_q = self._account_failures.pop(username, None)
        if acc_q is not None:
            self._prune(acc_q, now)
        prior = len(acc_q) if acc_q else 0
        if prior >= self.t.per_account:
            # A success right after a burst of failures may mean the attack worked.
            return [{"kind": "login_success_after_failures", "severity": "critical",
                     "target_username": username, "prior_failures": prior,
                     "window_seconds": int(self.t.window_s)}]
        return []

    def sweep(self, now: float) -> None:
        """Drop expired state so memory stays bounded."""
        for store in (self._ip_failures, self._account_failures):
            for key in list(store):
                self._prune(store[key], now)
                if not store[key]:
                    del store[key]
        cutoff = now - self.t.cooldown_s
        for key in [k for k, ts in self._last_alert.items() if ts < cutoff]:
            del self._last_alert[key]