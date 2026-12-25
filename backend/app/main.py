import logging

import psycopg
from fastapi import FastAPI
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import JSONResponse

from app.api.routes.questions import router as questions_router
from app.api.routes.v1 import router as v1_router
from app.core import config
from app.core.database import get_db_connection
from app.core.errors import register_error_handlers

logger = logging.getLogger(__name__)

app = FastAPI(
    title="Medical MCQ Validation and RAG Generation API",
    description="API for medical MCQ ingestion, validation, retrieval, and generation.",
    version="1.0.0",
)

register_error_handlers(app)
app.include_router(questions_router, prefix="/api/v1")
app.include_router(v1_router, prefix="/api/v1")
app.include_router(questions_router, include_in_schema=False)  # original paths

app.add_middleware(
    CORSMiddleware,
    allow_origins=config.cors_origins(),
    allow_credentials=True,
    allow_methods=["*"],
    allow_headers=["*"],
)


@app.get("/")
def root():
    return {"message": "Medical MCQ API is running"}


@app.get("/health")
def health_check():
    return {"status": "healthy", "llm_provider": config.llm_provider()}


@app.get("/db-health")
def database_health_check():
    try:
        with get_db_connection() as conn:
            subjects_count = conn.execute("SELECT count(*) FROM subjects").fetchone()[0]
            questions_count = conn.execute("SELECT count(*) FROM questions").fetchone()[0]
    except psycopg.Error as exc:
        logger.error("database health check failed: %s", exc)
        return JSONResponse(status_code=503, content={
            "status": "disconnected", "message": "Database query failed"})
    return {
        "status": "connected",
        "database_access": "verified",
        "subjects_table_access": subjects_count,
        "questions_table_access": questions_count,
    }
