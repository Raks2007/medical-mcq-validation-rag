"""Application errors and their mapping to the API error envelope."""

import logging

import psycopg
from fastapi import FastAPI, Request
from fastapi.encoders import jsonable_encoder
from fastapi.exceptions import RequestValidationError
from fastapi.responses import JSONResponse
from starlette.exceptions import HTTPException as StarletteHTTPException

logger = logging.getLogger(__name__)


class AppError(Exception):
    status_code = 500
    code = "INTERNAL_ERROR"

    def __init__(self, message: str, code: str | None = None):
        super().__init__(message)
        self.message = message
        if code:
            self.code = code


class UnauthorizedError(AppError):
    status_code = 401
    code = "NOT_SIGNED_IN"


class ForbiddenError(AppError):
    status_code = 403
    code = "FORBIDDEN"


class TooManyRequestsError(AppError):
    status_code = 429
    code = "TOO_MANY_ATTEMPTS"


class NotFoundError(AppError):
    status_code = 404
    code = "RESOURCE_NOT_FOUND"


class ConflictError(AppError):
    status_code = 409
    code = "CONFLICT"


class InvalidRequestError(AppError):
    status_code = 422
    code = "INVALID_REQUEST"


class UpstreamResponseError(AppError):
    """The AI provider answered, but the answer is not usable."""

    status_code = 502
    code = "INVALID_PROVIDER_RESPONSE"


class DependencyUnavailableError(AppError):
    status_code = 503
    code = "DEPENDENCY_UNAVAILABLE"


# SQLSTATE -> (HTTP status, code, safe message). MQ* are raised by schema V3.
_DB_ERRORS = {
    "MQ001": (409, "STALE_CONTENT", "The question changed. Reload it and try again."),
    "MQ002": (409, "JOB_LEASE_LOST", "The background job is no longer held by this worker."),
    "MQ003": (409, "IMMUTABLE_RECORD", "This record can no longer be changed."),
    "MQ004": (409, "INVALID_STATE", "This action is not allowed in the current state."),
    "P0002": (404, "RESOURCE_NOT_FOUND", "The requested resource could not be found."),
    "23505": (409, "DUPLICATE", "A record with the same identity already exists."),
    "23503": (422, "INVALID_REFERENCE", "A referenced record does not exist."),
    "23514": (422, "INVALID_REQUEST", "The data violates a database rule."),
}


def _envelope(status: int, code: str, message: str, details=None) -> JSONResponse:
    return JSONResponse(
        status_code=status,
        content={"error": {"code": code, "message": message, "details": details or []}},
    )


def register_error_handlers(app: FastAPI) -> None:
    @app.exception_handler(AppError)
    def handle_app_error(_: Request, exc: AppError):
        return _envelope(exc.status_code, exc.code, exc.message)

    @app.exception_handler(RequestValidationError)
    def handle_validation_error(_: Request, exc: RequestValidationError):
        details = [
            {"field": ".".join(str(p) for p in e["loc"][1:]), "message": e["msg"]}
            for e in exc.errors()
        ]
        return _envelope(422, "INVALID_REQUEST", "The request is invalid.",
                         jsonable_encoder(details))

    @app.exception_handler(StarletteHTTPException)
    def handle_http_error(_: Request, exc: StarletteHTTPException):
        code = "RESOURCE_NOT_FOUND" if exc.status_code == 404 else "HTTP_ERROR"
        return _envelope(exc.status_code, code, str(exc.detail))

    @app.exception_handler(psycopg.Error)
    def handle_database_error(_: Request, exc: psycopg.Error):
        logger.error("database error %s: %s", exc.sqlstate, exc)
        if exc.sqlstate in _DB_ERRORS:
            return _envelope(*_DB_ERRORS[exc.sqlstate])
        if isinstance(exc, psycopg.DataError):  # e.g. a number that is too large
            return _envelope(422, "INVALID_REQUEST", "The request contains an invalid value.")
        if isinstance(exc, psycopg.OperationalError):
            return _envelope(503, "DATABASE_UNAVAILABLE", "The database is unavailable.")
        return _envelope(500, "INTERNAL_ERROR", "An unexpected error occurred.")

    @app.exception_handler(Exception)
    def handle_unexpected_error(_: Request, exc: Exception):
        logger.exception("unexpected error", exc_info=exc)
        return _envelope(500, "INTERNAL_ERROR", "An unexpected error occurred.")
