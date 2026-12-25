import os

import psycopg

from app.core import config  # noqa: F401  (loads backend/.env)


def get_db_connection():
    """Open a connection. Used as a context manager it commits on success,
    rolls back on error, and closes."""
    return psycopg.connect(
        host=os.getenv("DB_HOST"),
        port=int(os.getenv("DB_PORT", "5432")),
        dbname=os.getenv("DB_NAME"),
        user=os.getenv("DB_USER"),
        password=os.getenv("DB_PASSWORD"),
        connect_timeout=5,
    )
