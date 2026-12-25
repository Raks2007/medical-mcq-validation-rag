from typing import Annotated

from fastapi import APIRouter, Depends
from pydantic import BaseModel, ConfigDict, Field

from app.core.auth import User, current_user, sign_in

router = APIRouter(prefix="/auth", tags=["Authentication"])


class SignIn(BaseModel):
    model_config = ConfigDict(extra="forbid")

    name: str = Field(min_length=1, max_length=200)
    password: str = Field(min_length=1, max_length=1000)


@router.post("/sign-in")
def sign_in_endpoint(request: SignIn):
    return sign_in(request.name, request.password)


@router.get("/me")
def current_user_endpoint(user: Annotated[User, Depends(current_user)]):
    return {"name": user.name, "role": user.role, "permissions": list(user.permissions)}
