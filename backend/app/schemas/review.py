from typing import Annotated, Literal

from pydantic import BaseModel, ConfigDict, Field, StringConstraints

Label = Literal["A", "B", "C", "D"]
Text = Annotated[str, StringConstraints(strip_whitespace=True, min_length=1, max_length=10000)]
OptionText = Annotated[str, StringConstraints(strip_whitespace=True, min_length=1, max_length=1000)]


class _Request(BaseModel):
    model_config = ConfigDict(extra="forbid")


class QuestionReview(_Request):
    decision: Literal["verify", "flag", "reject"]
    note: str | None = Field(default=None, max_length=2000)
    content_version: int = Field(gt=0, description="The version the reviewer looked at")


class CorrectionProposal(_Request):
    note: str | None = Field(default=None, max_length=2000)
    content_version: int = Field(gt=0)
    question_text: Text | None = None
    explanation: Text | None = None
    correct_option: Label | None = None
    options: dict[Label, OptionText] | None = None


class CorrectionDecision(_Request):
    decision: Literal["approved", "rejected"]
    note: str | None = Field(default=None, max_length=2000)


class ValidationBatch(_Request):
    subject_id: int | None = Field(default=None, gt=0)
    limit: int = Field(default=10, ge=1, le=100)


class IngestionRequest(_Request):
    limit: int = Field(default=500, ge=1, le=5000, description="Questions to import")


class GenerationRequest(_Request):
    subject_id: int = Field(gt=0)
    topic_id: int | None = Field(
        default=None, gt=0,
        description="Empty = the whole subject, including questions without a topic")
    keyword: Annotated[str, StringConstraints(strip_whitespace=True, max_length=200)] | None = None
