
from typing import Literal

from pydantic import BaseModel, ConfigDict, Field, model_validator


class QuestionOptionInput(BaseModel):
    model_config = ConfigDict(
        str_strip_whitespace=True,
        extra="forbid"
    )

    option_label: Literal["A", "B", "C", "D"]

    option_text: str = Field(
        min_length=1,
        max_length=1000
    )

    is_correct: bool = False


class QuestionCreate(BaseModel):
    model_config = ConfigDict(
        str_strip_whitespace=True,
        extra="forbid"
    )

    external_id: str = Field(
        min_length=1,
        max_length=100
    )

    dataset_split: Literal["train", "validation", "test"]

    question_text: str = Field(
        min_length=1,
        max_length=10000
    )

    explanation: str | None = Field(
        default=None,
        max_length=10000
    )

    subject_id: int = Field(gt=0)
    topic_id: int | None = Field(default=None, gt=0)

    difficulty: Literal["easy", "medium", "hard"] | None = None

    options: list[QuestionOptionInput] = Field(
        min_length=4,
        max_length=4
    )

    @model_validator(mode="after")
    def validate_options(self):
        labels = [option.option_label for option in self.options]

        if set(labels) != {"A", "B", "C", "D"}:
            raise ValueError(
                "Options must contain A, B, C and D."
            )

        if sum(option.is_correct for option in self.options) != 1:
            raise ValueError(
                "Exactly one option must be correct."
            )

        return self
