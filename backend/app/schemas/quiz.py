from pydantic import BaseModel, ConfigDict, Field, field_validator

from app.schemas.review import Label

MAX_QUESTIONS = 50


class QuizAnswer(BaseModel):
    model_config = ConfigDict(extra="forbid")

    question_id: int = Field(gt=0)
    content_version: int = Field(gt=0, description="The version the person was shown")
    chosen: Label | None = Field(default=None, description="Empty = not answered")


class QuizSubmission(BaseModel):
    model_config = ConfigDict(extra="forbid")

    answers: list[QuizAnswer] = Field(min_length=1, max_length=MAX_QUESTIONS)

    @field_validator("answers")
    @classmethod
    def one_answer_each(cls, answers: list[QuizAnswer]) -> list[QuizAnswer]:
        if len({a.question_id for a in answers}) != len(answers):
            raise ValueError("Each question may be answered once.")
        return answers
