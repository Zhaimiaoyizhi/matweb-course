"""PG wire protocol over two SSH sessions. No TCP port is forwarded."""
import os
import shlex
import subprocess
import tomllib
from contextlib import contextmanager
from pathlib import Path

import pg8000.dbapi as pg
import simplejson

OPTIONS = ["-T", "-oBatchMode=yes", "-oStrictHostKeyChecking=yes",
           "-oUpdateHostKeys=no", "-oConnectTimeout=6",
           "-oServerAliveInterval=5", "-oServerAliveCountMax=2",
           "-oClearAllForwardings=yes", "-oForwardAgent=no"]


class SSHStream:
    """Expose SSH stdin/stdout as the buffered transport expected by pg8000."""
    def __init__(self, process):
        self.read = process.stdout.read
        self.write = process.stdin.write
        self.flush = process.stdin.flush

    def makefile(self, mode):
        return self

    def close(self):
        pass  # The owning context always closes the subprocess and its pipes.


class ReadSession:
    def __init__(self, cursor):
        self.cursor = cursor

    def execute(self, query, params=()):
        self.cursor.execute(query, params)
        return self

    def fetchone(self):
        row = self.cursor.fetchone()
        return dict(zip((col[0] for col in self.cursor.description), row)) if row else None

    def fetchall(self):
        keys = [col[0] for col in self.cursor.description]
        return [dict(zip(keys, row)) for row in self.cursor.fetchall()]


@contextmanager
def connect():
    cfg = tomllib.loads(Path(os.environ["COURSE_LIVE_CONFIG"]).read_text(encoding="utf-8"))
    remote = shlex.join(["ssh", *OPTIONS, cfg["destination"], shlex.join(["nc", "-N", "-U", cfg["socket"]])])
    cmd = ["ssh", *OPTIONS, cfg["jump"], remote]
    with subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as child:
        try:
            with pg.connect(user=cfg["role"], database=cfg["database"], sock=SSHStream(child),
                            ssl_context=False, application_name="course_readonly",
                            startup_params={"default_transaction_read_only": "on",
                                            "statement_timeout": "20000",
                                            "idle_in_transaction_session_timeout": "15000"}) as conn:
                conn.register_in_adapter(3802, lambda value: simplejson.loads(value, use_decimal=True))
                cursor = conn.cursor()
                cursor.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY")
                session = ReadSession(cursor)
                flags = session.execute("""SELECT current_setting('transaction_read_only') AS ro,
                    has_table_privilege('public.observation', 'UPDATE') AS writable,
                    pg_has_role('matreview_editor','MEMBER') AS editor""").fetchone()
                if flags != {"ro": "on", "writable": False, "editor": False}:
                    raise PermissionError("Unexpected database permissions")
                yield session
        finally:
            if child.poll() is None:
                child.terminate()
