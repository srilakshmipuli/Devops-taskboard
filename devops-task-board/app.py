# =============================================================================
# DevOps Task Board — v2
#
# Task 3.2: task storage moved from in-process memory to PostgreSQL (RDS).
#
# Why (proven in Task 3.1): the in-memory version lost tasks on Pod restart
# and every replica had its own list. A shared database fixes both.
#
# Readme requirements implemented here:
#   1. All existing API endpoints behave exactly as before (same routes,
#      same status codes, same response shapes).
#   2. Every SQL statement is parameterized (%s placeholders) — no string
#      concatenation, so task titles can never become SQL.
#   3. /readyz returns 503 when the database is unreachable.
#   4. /healthcheck NEVER touches the database — a DB outage must not make
#      Kubernetes restart healthy Pods.
#   5. The tasks table is created at startup with IF NOT EXISTS — safe when
#      several Pods start together, never drops existing data.
#   6. If the database is unreachable at startup the app keeps running,
#      reports not ready, and retries until it connects.
#   7. Database errors are logged without ever logging credentials.
#
# Configuration comes from environment variables:
#   ConfigMap: DB_HOST, DB_PORT, DB_NAME, DB_SSLMODE
#   Secret:    DB_USER, DB_PASSWORD
# =============================================================================

import json
import logging
import os
import sys
import threading
import time
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlparse

import psycopg2
from psycopg2.pool import PoolError, ThreadedConnectionPool

logging.basicConfig(
    level=logging.INFO,
    format='%(asctime)s %(levelname)s %(message)s',
    stream=sys.stdout
)

logger = logging.getLogger('devops-task-board')

ROOT = Path(__file__).resolve().parent

# -----------------------------------------------------------------------------
# Database configuration (injected by Kubernetes as environment variables)
# -----------------------------------------------------------------------------
DB_HOST = os.environ.get('DB_HOST', '')
DB_PORT = os.environ.get('DB_PORT', '5432')
DB_NAME = os.environ.get('DB_NAME', 'taskboard')
DB_SSLMODE = os.environ.get('DB_SSLMODE', 'require')
DB_USER = os.environ.get('DB_USER', '')
DB_PASSWORD = os.environ.get('DB_PASSWORD', '')

# Connection pool: ThreadingHTTPServer serves each connection in its own
# thread, and psycopg2 connections must not be shared across threads —
# a pool hands every request thread its own connection.
POOL_MIN = 1
POOL_MAX = 32

_pool = None
_pool_lock = threading.Lock()
db_ready = False


class DbUnavailable(Exception):
    """Raised when the database cannot be used right now."""


def log_db_error(error, context):
    # Requirement 7: log the error class and Postgres code only.
    # Never log the DSN, connection string, or password.
    logger.error(
        'Database error during %s: %s (pgcode=%s)',
        context,
        error,
        getattr(error, 'pgcode', None)
    )


def connect_kwargs():
    return {
        'host': DB_HOST,
        'port': DB_PORT,
        'dbname': DB_NAME,
        'user': DB_USER,
        'password': DB_PASSWORD,
        'sslmode': DB_SSLMODE,
        'connect_timeout': 3,
        'application_name': 'task-board',
    }


def ensure_schema(conn):
    # Requirement 5: idempotent migration. IF NOT EXISTS is safe when several
    # Pods run it concurrently (Postgres serializes DDL) and never drops data.
    with conn.cursor() as cur:
        cur.execute(
            '''
            CREATE TABLE IF NOT EXISTS tasks (
                id         BIGSERIAL   PRIMARY KEY,
                title      TEXT        NOT NULL,
                done       BOOLEAN     NOT NULL DEFAULT FALSE,
                created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
            )
            '''
        )
    conn.commit()


def create_pool():
    global _pool
    with _pool_lock:
        if _pool is not None:
            return _pool

        _pool = ThreadedConnectionPool(
            POOL_MIN, POOL_MAX, **connect_kwargs()
        )

        conn = _pool.getconn()
        try:
            ensure_schema(conn)
        except psycopg2.Error:
            try:
                conn.rollback()
            finally:
                _pool.putconn(conn, close=True)
                _pool = None
            raise
        _pool.putconn(conn)

        return _pool


def reset_pool():
    global _pool, db_ready
    with _pool_lock:
        if _pool is not None:
            try:
                _pool.closeall()
            except psycopg2.Error:
                pass
            _pool = None
        db_ready = False


def run_db(query):
    """Run query(conn) on a pooled connection; commit on success."""
    global db_ready

    if not DB_HOST or not DB_USER:
        logger.error('Database configuration missing (DB_HOST/DB_USER/DB_PASSWORD)')
        raise DbUnavailable()

    try:
        pool = create_pool()
        db_ready = True
    except psycopg2.Error as error:
        log_db_error(error, 'connect')
        reset_pool()
        raise DbUnavailable()

    try:
        conn = pool.getconn()
    except PoolError as error:
        log_db_error(error, 'pool exhausted')
        raise DbUnavailable()

    try:
        result = query(conn)
        conn.commit()
        pool.putconn(conn)  # success path: connection goes back to the pool
        return result
    except psycopg2.OperationalError as error:
        # Connection-level failure: the pool may be stale (network blip,
        # RDS restart) — throw it away so the next request reconnects.
        try:
            conn.rollback()
        except psycopg2.Error:
            pass
        pool.putconn(conn, close=True)
        log_db_error(error, 'query')
        reset_pool()
        raise DbUnavailable()
    except psycopg2.Error as error:
        try:
            conn.rollback()
        except psycopg2.Error:
            pass
        pool.putconn(conn)
        log_db_error(error, 'query')
        raise


def retry_loop():
    """Requirement 6: keep retrying until the database connects."""
    if not DB_HOST or not DB_USER:
        logger.error(
            'DB_HOST/DB_USER not set — database features disabled '
            '(readiness will report not ready)'
        )
        return

    delay = 5
    while True:
        try:
            create_pool()
            db_ready = True
            logger.info('Database connection established, schema ensured')
            return
        except psycopg2.Error as error:
            log_db_error(error, 'startup retry')
            logger.info('Retrying database connection in %s seconds', delay)
            time.sleep(delay)


# -----------------------------------------------------------------------------
# Query helpers — every statement is parameterized (requirement 2)
# -----------------------------------------------------------------------------
def list_tasks(conn):
    with conn.cursor() as cur:
        cur.execute('SELECT id, title, done FROM tasks ORDER BY id')
        return [
            {'id': row[0], 'title': row[1], 'done': row[2]}
            for row in cur.fetchall()
        ]


def create_task(conn, title):
    with conn.cursor() as cur:
        cur.execute(
            'INSERT INTO tasks (title, done) VALUES (%s, %s) RETURNING id',
            (title, False)
        )
        task_id = cur.fetchone()[0]

    return {'id': task_id, 'title': title, 'done': False}


def update_task(conn, task_id, done):
    with conn.cursor() as cur:
        cur.execute(
            'UPDATE tasks SET done = %s WHERE id = %s RETURNING id, title, done',
            (done, task_id)
        )
        row = cur.fetchone()

    if row is None:
        return None

    return {'id': row[0], 'title': row[1], 'done': row[2]}


def delete_task(conn, task_id):
    with conn.cursor() as cur:
        cur.execute('DELETE FROM tasks WHERE id = %s RETURNING id', (task_id,))
        row = cur.fetchone()

    return row[0] if row else None


def ping_database(conn):
    # A REAL round-trip. An idle commit on a pooled connection proves
    # nothing — it may not touch the network at all. Task 5 check 7
    # caught exactly that: dead connections reported 'ready' while the
    # database was unreachable. SELECT 1 forces the server to answer,
    # so a dead pool fails here immediately.
    with conn.cursor() as cur:
        cur.execute('SELECT 1')
        cur.fetchone()


def database_reachable():
    """Real database check used by /readyz (readme requirement 3)."""
    try:
        run_db(ping_database)
        return True
    except (DbUnavailable, psycopg2.Error):
        return False


class Handler(BaseHTTPRequestHandler):

    def log_message(self, fmt, *args):
        logger.info('%s %s', self.address_string(), fmt % args)

    def send_bytes(
        self,
        code,
        body,
        content_type='application/json; charset=utf-8'
    ):
        self.send_response(code)
        self.send_header('Content-Type', content_type)
        self.send_header('Content-Length', str(len(body)))
        self.send_header('X-Content-Type-Options', 'nosniff')
        self.end_headers()
        self.wfile.write(body)

    def respond(self, code, obj):
        self.send_bytes(code, json.dumps(obj).encode('utf-8'))

    def read_json(self):
        try:
            size = int(self.headers.get('Content-Length', '0'))

            if not 0 < size <= 4096:
                return None

            obj = json.loads(self.rfile.read(size))

            return obj if isinstance(obj, dict) else None

        except (ValueError, json.JSONDecodeError):
            return None

    def now_iso(self):
        return datetime.now(timezone.utc).isoformat()

    # -------------------------------------------------------------------------
    # GET: /healthcheck, /readyz, /api/tasks, static files
    # -------------------------------------------------------------------------
    def do_GET(self):
        path = urlparse(self.path).path

        # Requirement 4: healthcheck is DB-independent by design
        if path == '/healthcheck':
            return self.respond(
                200,
                {'status': 'healthy', 'timestamp': self.now_iso()}
            )

        # Requirement 3: readiness reflects database reachability
        if path == '/readyz':
            if database_reachable():
                return self.respond(
                    200,
                    {'status': 'ready', 'timestamp': self.now_iso()}
                )

            return self.respond(
                503,
                {'status': 'not ready', 'timestamp': self.now_iso()}
            )

        if path == '/api/tasks':
            try:
                tasks = run_db(list_tasks)
            except DbUnavailable:
                return self.respond(503, {'error': 'Database unavailable'})
            except psycopg2.Error:
                return self.respond(500, {'error': 'Internal server error'})

            return self.respond(200, {'tasks': tasks})

        files = {
            '/': (
                'index.html',
                'text/html; charset=utf-8'
            ),
            '/static/styles.css': (
                'static/styles.css',
                'text/css; charset=utf-8'
            ),
            '/static/app.js': (
                'static/app.js',
                'application/javascript; charset=utf-8'
            ),
            '/static/images/logo.svg': (
                'static/images/logo.svg',
                'image/svg+xml'
            ),
            '/static/images/empty-state.svg': (
                'static/images/empty-state.svg',
                'image/svg+xml'
            )
        }

        if path not in files:
            return self.respond(404, {'error': 'Not found'})

        filename, content_type = files[path]

        return self.send_bytes(
            200,
            (ROOT / filename).read_bytes(),
            content_type
        )

    # -------------------------------------------------------------------------
    # POST /api/tasks
    # -------------------------------------------------------------------------
    def do_POST(self):
        if urlparse(self.path).path != '/api/tasks':
            return self.respond(404, {'error': 'Not found'})

        obj = self.read_json()
        title = obj.get('title') if obj else None

        if (
            not isinstance(title, str)
            or not title.strip()
            or len(title.strip()) > 120
        ):
            return self.respond(
                400,
                {'error': 'Title must contain 1–120 characters'}
            )

        try:
            task = run_db(lambda conn: create_task(conn, title.strip()))
        except DbUnavailable:
            return self.respond(503, {'error': 'Database unavailable'})
        except psycopg2.Error:
            return self.respond(500, {'error': 'Internal server error'})

        logger.info('Created task id=%s', task['id'])

        return self.respond(201, task)

    # -------------------------------------------------------------------------
    # PATCH /api/tasks/<id>
    # -------------------------------------------------------------------------
    def do_PATCH(self):
        path = urlparse(self.path).path

        if not path.startswith('/api/tasks/'):
            return self.respond(404, {'error': 'Not found'})

        try:
            task_id = int(path.rsplit('/', 1)[-1])
        except ValueError:
            return self.respond(404, {'error': 'Not found'})

        obj = self.read_json()

        if not obj or not isinstance(obj.get('done'), bool):
            return self.respond(
                400,
                {'error': 'done must be boolean'}
            )

        try:
            task = run_db(lambda conn: update_task(conn, task_id, obj['done']))
        except DbUnavailable:
            return self.respond(503, {'error': 'Database unavailable'})
        except psycopg2.Error:
            return self.respond(500, {'error': 'Internal server error'})

        if task is None:
            return self.respond(404, {'error': 'Task not found'})

        return self.respond(200, task)

    # -------------------------------------------------------------------------
    # DELETE /api/tasks/<id>
    # -------------------------------------------------------------------------
    def do_DELETE(self):
        path = urlparse(self.path).path

        if not path.startswith('/api/tasks/'):
            return self.respond(404, {'error': 'Not found'})

        try:
            task_id = int(path.rsplit('/', 1)[-1])
        except ValueError:
            return self.respond(404, {'error': 'Not found'})

        try:
            deleted = run_db(lambda conn: delete_task(conn, task_id))
        except DbUnavailable:
            return self.respond(503, {'error': 'Database unavailable'})
        except psycopg2.Error:
            return self.respond(500, {'error': 'Internal server error'})

        if deleted is None:
            return self.respond(404, {'error': 'Task not found'})

        return self.respond(200, {'deleted': deleted})


if __name__ == '__main__':
    port = int(os.environ.get('PORT', '8080'))

    # Requirement 6: retry in the background — the HTTP server starts
    # immediately even if the database is down, and /readyz reports 503
    # until the connection succeeds.
    threading.Thread(target=retry_loop, daemon=True).start()

    server = ThreadingHTTPServer(
        ('0.0.0.0', port),
        Handler
    )

    logger.info(
        'DevOps Task Board v2 listening on port %s (db_host=%s)',
        port,
        DB_HOST or '<not set>'
    )

    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
