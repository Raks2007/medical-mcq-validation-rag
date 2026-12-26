# Antigravity Prompt Playbook
## Medical MCQ Validation & RAG Generation System

**Document Version:** 1.0  
**Purpose:** Establish reusable prompting guidelines and templates for AI-assisted software development.

---

## 1. Introduction

This Prompt Playbook provides standardized prompts for using Antigravity during the development of the Medical MCQ Validation and RAG Generation System.

It aims to improve the accuracy, consistency and usefulness of AI-generated development outputs.

## 2. Structured Prompting Guidelines

A well-structured prompt should contain five elements:

| Element | Purpose |
|---|---|
| Role | Defines the expertise the AI should assume. |
| Task | Specifies what the AI must accomplish. |
| Context | Provides relevant project information. |
| Constraints | Defines rules and limitations. |
| Expected Output | Specifies the required response format. |

### General Prompt Template

```text
Role: Act as a [ROLE].

Task: [TASK DESCRIPTION]

Project Context:
[RELEVANT PROJECT DETAILS]

Requirements:
[FUNCTIONAL REQUIREMENTS]

Constraints:
[RULES AND LIMITATIONS]

Expected Output:
[EXPECTED FORMAT]
```

---

## 3. Reusable Prompt Templates

### Prompt 01 – Backend Architecture Blueprint

**Role:** Act as a senior Python backend architect.

**Task:** Design the backend architecture for the Medical MCQ Validation and RAG Generation System.

**Project Context:**
- Frontend: React
- Backend: Python and FastAPI
- Database: PostgreSQL with pgvector
- AI integration: LLMs and embedding models

**Functional Requirements:**
1. Import MCQs from the MedMCQA dataset.
2. Validate MCQ subjects, topics and correct answers using an LLM.
3. Store validation results and suggested corrections.
4. Generate embeddings for verified MCQs.
5. Store and retrieve embeddings using pgvector.
6. Generate new MCQs using RAG.

**Constraints:**
- Follow SOLID principles.
- Maintain modular architecture.
- Separate business logic from API routes.
- Avoid unnecessary complexity.
- Do not introduce technologies outside the specified stack without justification.

**Expected Output:**
1. Overall backend architecture.
2. Individual module responsibilities.
3. API endpoint suggestions.
4. Database interaction flow.
5. LLM integration flow.
6. Explanation of module communication.

Clearly distinguish confirmed requirements from assumptions and recommendations.

### Prompt 02 – PostgreSQL Database Schema Design

**Role:** Act as a senior PostgreSQL database architect.

**Task:** Design a relational database schema for the Medical MCQ Validation and RAG Generation System.

**Technology:**
- PostgreSQL
- pgvector

**Requirements:**

Create a schema covering:

1. MCQs:
   - Question ID
   - Question text
   - Four answer options
   - Correct answer
   - Explanation
   - Subject
   - Topic

2. Validation results:
   - Validation ID
   - Associated question ID
   - Validation status
   - Suggested corrections
   - Validation details

3. Embeddings:
   - Embedding ID
   - Associated question ID
   - Vector embedding

4. Include subject, topic and difficulty metadata for RAG retrieval.

5. Define primary keys, foreign keys and appropriate relationships.

**Constraints:**
- Use PostgreSQL-compatible data types.
- Use pgvector for vector storage.
- Avoid unnecessary data duplication.
- Follow good database design practices.
- Do not invent additional business requirements.

**Expected Output:**
1. Table definitions.
2. Column names and data types.
3. Primary and foreign keys.
4. Relationships between tables.
5. SQL CREATE TABLE statements.
6. Explanation of design decisions.

Clearly identify assumptions and requirements needing clarification.

### Prompt 03 – QA Test Case Generation

**Role:** Act as an experienced Software QA Engineer.

**Task:** Generate functional test cases for the Medical MCQ Validation and RAG Generation System.

**Project Technology:**
- React
- Python and FastAPI
- PostgreSQL with pgvector
- LLM-based MCQ validation
- RAG-based MCQ generation

**Modules to Test:**
1. Data Ingestion
2. LLM Validation
3. RAG Indexing and Vector Storage
4. MCQ Generation

**Requirements:**

Generate test cases covering:
- Successful data ingestion.
- Missing or invalid MCQ fields.
- Correct and incorrect subject/topic labels.
- Correct and incorrect marked answers.
- Validation status assignment.
- Human review of suggested corrections.
- Embedding generation and storage.
- Metadata filtering and vector similarity retrieval.
- Retrieval of relevant verified MCQs.
- Successful MCQ generation.
- Valid JSON output.
- Missing or invalid generated output fields.

**Constraints:**
- Include positive and negative test cases.
- Use realistic test data where appropriate.
- Do not assume unspecified application behavior.
- Identify requirements needing clarification.

**Expected Output:**

Present test cases in a table containing:

1. Test Case ID
2. Module
3. Test Scenario
4. Preconditions
5. Test Steps
6. Test Input
7. Expected Result
8. Priority

Include a brief explanation of each test case.

---

## 4. AI Output Evaluation Checklist

AI-generated outputs must be reviewed before being accepted into the project.

| Evaluation Area | What to Check |
|---|---|
| Accuracy | Is the technical information correct? |
| Completeness | Are all relevant RTM requirements covered? |
| Consistency | Does the output follow the approved technology stack? |
| Clarity | Is the output understandable and usable? |
| Traceability | Can the output be linked to project requirements? |

### Evaluation Guidelines

- Do not blindly accept AI-generated code or architecture.
- Compare generated outputs against the approved RTM.
- Verify technical suggestions before implementation.
- Identify assumptions and unsupported recommendations.
- Request corrections when requirements are missed.

## 5. Prompt Refinement Guidelines

Prompt refinement is the process of improving instructions when an AI-generated response is incomplete, inaccurate or unclear.

Recommended approach:

1. Identify the problem in the generated response.
2. Refer to the missing or incorrect requirement.
3. Provide a more specific instruction.
4. Request a revised response.
5. Review the revised output again.

**Example:**

Initial instruction:

"Design the database schema."

Refined instruction:

"Redesign the schema using PostgreSQL and pgvector. Include MCQ, validation and embedding tables with appropriate primary and foreign keys. Follow the requirements in the RTM."

## 6. General Best Practices

1. Provide sufficient project context before requesting work.
2. Use clear and specific instructions.
3. Break complex tasks into smaller steps.
4. Specify the expected output format.
5. Avoid vague or conflicting requirements.
6. Review AI-generated results before accepting them.
7. Refine prompts based on output quality.
8. Maintain consistency with the project RTM.

---

## 7. Conclusion

This Prompt Playbook establishes a reusable approach to AI-assisted development using Antigravity.

The templates cover three important development activities: backend architecture design, database schema generation and QA test case generation.

These prompts should be refined and validated through practical use during the project development process.