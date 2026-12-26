import logging
from pathlib import Path

import psycopg
from fastapi import Depends, FastAPI, Request
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import FileResponse, JSONResponse

from app.api.routes.auth import router as auth_router
from app.api.routes.questions import router as questions_router
from app.api.routes.quiz import router as quiz_router
from app.api.routes.v1 import router as v1_router
from app.core import config
from app.core.auth import require
from app.core.database import get_db_connection
from app.core.errors import register_error_handlers
from app.core.security import SecurityMiddleware

logger = logging.getLogger(__name__)

# Built with `npm run build`. If it exists, this server also serves the website.
FRONTEND_DIR = Path(__file__).resolve().parents[2] / "frontend" / "dist"
_NOT_PAGES = ("/api/", "/docs", "/redoc", "/openapi.json", "/health", "/db-health")

app = FastAPI(
    title="Medical MCQ Validation and RAG Generation API",
    description="API for medical MCQ ingestion, validation, retrieval, and generation.",
    version="1.0.0",
)

register_error_handlers(app)
signed_in = [Depends(require("read"))]  # routes add stricter permissions
app.include_router(auth_router, prefix="/api/v1")
app.include_router(quiz_router, prefix="/api/v1")
app.include_router(questions_router, prefix="/api/v1", dependencies=signed_in)
app.include_router(v1_router, prefix="/api/v1", dependencies=signed_in)
app.include_router(questions_router, include_in_schema=False, dependencies=signed_in)  # original paths

app.add_middleware(
    CORSMiddleware,
    allow_origins=config.cors_origins(),
    allow_credentials=True,
    allow_methods=["*"],
    allow_headers=["*"],
)


def _website_file(path: str) -> Path | None:
    """Looked up in the list of built files, never opened by the requested name:
    on Windows a name such as \\\\host\\share would connect to that computer."""
    files = {f"/{file.relative_to(FRONTEND_DIR).as_posix()}": file
             for file in FRONTEND_DIR.rglob("*") if file.is_file()}
    return files.get(path)


@app.middleware("http")
async def serve_frontend(request: Request, call_next):
    """A browser opening a page gets the website; every other request is an API
    call. The two share paths such as /questions/5."""
    path = request.url.path
    if request.method == "GET" and (FRONTEND_DIR / "index.html").is_file():
        if file := _website_file(path):
            return FileResponse(file)
        if "text/html" in request.headers.get("accept", "") and not path.startswith(_NOT_PAGES):
            return FileResponse(FRONTEND_DIR / "index.html",
                                headers={"Cache-Control": "no-cache"})
    return await call_next(request)


app.add_middleware(SecurityMiddleware)  # added last, so it runs first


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
