from typing import Annotated

from fastapi import APIRouter, Depends, Request
from pydantic import BaseModel, ConfigDict, Field

from app.core.auth import User, current_user, sign_in
from app.core.security import client_address

router = APIRouter(prefix="/auth", tags=["Authentication"])


class SignIn(BaseModel):
    model_config = ConfigDict(extra="forbid")

    name: str = Field(min_length=1, max_length=200)
    password: str = Field(min_length=1, max_length=1000)


@router.post("/sign-in")
def sign_in_endpoint(body: SignIn, request: Request):
    return sign_in(body.name, body.password, client_address(request))


@router.get("/me")
def current_user_endpoint(user: Annotated[User, Depends(current_user)]):
    return {"name": user.name, "role": user.role, "permissions": list(user.permissions)}
