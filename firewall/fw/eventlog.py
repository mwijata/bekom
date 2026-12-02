import json
import logging
import os
import sys
from datetime import datetime, timezone
from logging.handlers import RotatingFileHandler


class EventLog:
    """One JSON object per line, to stdout and (optionally) a rotating file."""

    def __init__(self, path: str | None):
        self._logger = logging.getLogger("bekom.fw.events")
        self._logger.setLevel(logging.INFO)
        self._logger.propagate = False
        self._logger.handlers.clear()
        fmt = logging.Formatter("%(message)s")

        stdout = logging.StreamHandler(sys.stdout)
        stdout.setFormatter(fmt)
        self._logger.addHandler(stdout)

        if path:
            try:
                os.makedirs(os.path.dirname(path), exist_ok=True)
                fh = RotatingFileHandler(path, maxBytes=10 * 1024 * 1024, backupCount=5, encoding="utf-8")
                fh.setFormatter(fmt)
                self._logger.addHandler(fh)
            except OSError as exc:
                print(f"bekom-fw: cannot write {path} ({exc}); logging to stdout only", file=sys.stderr)

    def emit(self, event: str, **fields) -> None:
        record = {"ts": datetime.now(timezone.utc).isoformat(timespec="milliseconds"), "event": event, **fields}
        self._logger.info(json.dumps(record, ensure_ascii=False, default=str))