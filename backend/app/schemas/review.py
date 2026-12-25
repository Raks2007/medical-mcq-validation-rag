from typing import Annotated, Literal

from pydantic import BaseModel, ConfigDict, Field, StringConstraints

Label = Literal["A", "B", "C", "D"]
Reviewer = Annotated[str, StringConstraints(strip_whitespace=True, min_length=1, max_length=200)]
Text = Annotated[str, StringConstraints(strip_whitespace=True, min_length=1, max_length=10000)]
OptionText = Annotated[str, StringConstraints(strip_whitespace=True, min_length=1, max_length=1000)]


class _Request(BaseModel):
    model_config = ConfigDict(extra="forbid")


class QuestionReview(_Request):
    decision: Literal["verify", "flag", "reject"]
    reviewer: Reviewer
    note: str | None = Field(default=None, max_length=2000)
    content_version: int = Field(gt=0, description="The version the reviewer looked at")


class CorrectionProposal(_Request):
    reviewer: Reviewer
    note: str | None = Field(default=None, max_length=2000)
    content_version: int = Field(gt=0)
    question_text: Text | None = None
    explanation: Text | None = None
    correct_option: Label | None = None
    options: dict[Label, OptionText] | None = None


class CorrectionDecision(_Request):
    decision: Literal["approved", "rejected"]
    reviewer: Reviewer
    note: str | None = Field(default=None, max_length=2000)


class CorrectionApply(_Request):
    reviewer: Reviewer


class ValidationBatch(_Request):
    subject_id: int | None = Field(default=None, gt=0)
    limit: int = Field(default=10, ge=1, le=100)


class GenerationRequest(_Request):
    subject_id: int = Field(gt=0)
    topic_id: int = Field(gt=0)
    keyword: Annotated[str, StringConstraints(strip_whitespace=True, max_length=200)] | None = None
