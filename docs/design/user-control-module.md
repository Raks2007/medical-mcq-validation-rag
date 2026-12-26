# User Control Module Specification

**Project:** Medical MCQ Validation & RAG Generation System\
**Document version:** 1.0\
**Status:** Draft -- proposed interface design pending mentor
clarification\
**Related documents:** Project Guide; Requirement Traceability Matrix
(RTM), Version 1.0

------------------------------------------------------------------------

## 1. Introduction

### 1.1 Purpose

This document identifies the user-facing functions supported by the
project requirements and describes their proposed module boundaries,
user flows, role-permission considerations, and edge cases.

The project guide defines three primary functional modules:

1.  Data Ingestion and LLM Validation
2.  RAG Indexing and Vector Storage
3.  RAG-Powered MCQ Generation

These are system-level functional modules. They do not all automatically
represent separate user-interface modules. This specification
distinguishes explicitly required user-facing functionality from
interface areas proposed to make system information accessible.

### 1.2 Scope and terminology

The term **confirmed** means that the project guide or RTM explicitly
describes the functionality. It does not mean that the functionality has
already been implemented.

The term **proposed** identifies a possible interface or behaviour that
is not explicitly required and needs confirmation before it is treated
as final scope.

The RTM records user roles, authentication, and permissions as a pending
clarification under AR-01. The correction approval workflow is also
pending clarification under AR-02.

------------------------------------------------------------------------

## 2. Identified User Control Modules

### 2.1 Explicitly specified user-facing functionality

  -----------------------------------------------------------------------
  Area              Functionality     Requirement       Status
                                      mapping           
  ----------------- ----------------- ----------------- -----------------
  MCQ Generation    Provides an       FR-20             Confirmed
  Interface         interface for                       
                    users to request                    
                    new medical MCQs.                   

  Subject Selection Allows the user   FR-21             Confirmed
                    to select a                         
                    medical subject.                    

  Topic Selection   Allows the user   FR-22             Confirmed
                    to select a topic                   
                    within the chosen                   
                    subject.                            

  Optional Keyword  Allows the user   FR-23             Confirmed
  Input             to enter an                         
                    optional                            
                    sub-concept or                      
                    keyword.                            

  Generation        Sends the         FR-24             Confirmed
  Request           subject, topic,                     
  Submission        and optional                        
                    keyword to                          
                    FastAPI.                            

  Human Review      Makes             FR-11, FR-12      Confirmed
                    LLM-suggested                       
                    corrections                         
                    available for                       
                    human inspection.                   
  -----------------------------------------------------------------------

Subject selection, topic selection, keyword input, and request
submission are sub-functions of the MCQ Generation Interface; they are
not necessarily separate application modules.

### 2.2 Proposed interface areas

  -----------------------------------------------------------------------
  Proposed area     Purpose           Related           Status
                                      requirement       
  ----------------- ----------------- ----------------- -----------------
  Question Viewing  Allow users to    FR-04             Proposed
                    inspect stored                      interface;
                    MCQs and their                      storage and
                    relevant fields.                    retrieval are
                                                        specified, but a
                                                        dedicated screen
                                                        is not.

  Validation Status Present the       FR-10             Proposed
  Viewing           validation status                   interface; status
                    of MCQs:                            assignment is
                    verified,                           specified, but a
                    flagged, or                         dedicated screen
                    corrected.                          is not.
  -----------------------------------------------------------------------

The project requirements do not explicitly specify a dashboard, login
screen, user-management screen, or administrative console. These should
not be added to the confirmed scope without mentor approval.

------------------------------------------------------------------------

## 3. Module Boundaries

This section describes the purpose, inputs, outputs, responsibilities,
and dependencies of each identified area.

### 3.1 MCQ Generation Interface

  -----------------------------------------------------------------------
  Attribute                           Specification
  ----------------------------------- -----------------------------------
  Purpose                             Provide an interface for requesting
                                      new medical MCQs.

  Inputs                              Selected subject, selected topic,
                                      and optional sub-concept or
                                      keyword.

  Outputs                             A generation request sent to the
                                      backend; the generated MCQ is
                                      expected to be presented to the
                                      user.

  Responsibilities                    Capture the user's selections and
                                      submit the generation request.

  Dependencies                        React frontend and FastAPI backend.

  Requirement mapping                 FR-20 to FR-24.
  -----------------------------------------------------------------------

The generation process continues through backend retrieval and LLM
generation, described in Section 4.1.

### 3.2 Human Review Interface

  -----------------------------------------------------------------------
  Attribute                           Specification
  ----------------------------------- -----------------------------------
  Purpose                             Make LLM-suggested corrections
                                      available for human inspection.

  Inputs                              Original MCQ information and
                                      LLM-suggested corrections.

  Outputs                             Review information; the exact
                                      approval or rejection outcome is
                                      not yet defined.

  Responsibilities                    Present suggested changes so that
                                      they can be inspected by a human
                                      reviewer.

  Dependencies                        LLM validation workflow, FastAPI
                                      backend, and PostgreSQL.

  Requirement mapping                 FR-11 and FR-12; AR-02.
  -----------------------------------------------------------------------

The RTM requires human review but does not define who performs the
review or how approval and rejection are recorded. Those details remain
pending.

### 3.3 Question Viewing -- Proposed Interface Area

  -----------------------------------------------------------------------
  Attribute                           Specification
  ----------------------------------- -----------------------------------
  Purpose                             Provide a possible interface for
                                      inspecting imported MCQs.

  Inputs                              Stored question, options,
                                      explanation, subject, topic, and
                                      marked correct answer.

  Outputs                             Displayed question information.

  Responsibilities                    If approved, display the relevant
                                      stored MCQ fields.

  Dependencies                        FastAPI backend and PostgreSQL.

  Requirement mapping                 FR-04.
  -----------------------------------------------------------------------

FR-04 requires preservation and retrieval of MCQ fields. It does not
explicitly require a dedicated question-browsing screen. This interface
area is therefore proposed, not confirmed.

### 3.4 Validation Status Viewing -- Proposed Interface Area

  -----------------------------------------------------------------------
  Attribute                           Specification
  ----------------------------------- -----------------------------------
  Purpose                             Provide a possible interface for
                                      inspecting MCQ validation statuses.

  Inputs                              Validation status associated with
                                      an MCQ.

  Outputs                             Displayed status information.

  Responsibilities                    If approved, present whether a
                                      question is verified, flagged, or
                                      corrected.

  Dependencies                        Validation pipeline, FastAPI
                                      backend, and PostgreSQL.

  Requirement mapping                 FR-10.
  -----------------------------------------------------------------------

FR-10 requires the system to assign a validation status. It does not
explicitly require a dedicated status dashboard or screen. This
interface area is proposed.

### 3.5 Module boundary summary

The React interface is responsible for collecting user input and
presenting information. FastAPI is responsible for receiving requests
and coordinating backend processing. PostgreSQL stores application
records, while the RAG and LLM components perform retrieval and
generation.

The user interface should not be described as directly performing LLM
validation, embedding generation, or vector similarity search. Those are
backend/system responsibilities.

------------------------------------------------------------------------

## 4. User Flows

### 4.1 MCQ Generation Flow

**Requirement mapping:** FR-20 to FR-33.

1.  The user opens the MCQ Generation Interface.
2.  The user selects a medical subject.
3.  The user selects a topic within the chosen subject.
4.  The user optionally enters a sub-concept or keyword.
5.  The user submits the generation request.
6.  The React frontend sends the subject, topic, and optional keyword to
    FastAPI.
7.  The backend applies subject and topic metadata filtering.
8.  The RAG retrieval process performs vector similarity search against
    verified MCQs.
9.  Up to three to five relevant verified MCQs are retrieved when enough
    suitable records are available.
10. The retrieved examples are provided to the LLM as context.
11. The LLM generates a new medical MCQ.
12. The generated response is required to contain valid JSON with the
    question, options A--D, `correct_option`, and
    `detailed_explanation`.
13. The generated result is returned for presentation in the interface.

**Output validation conditions from the project guide:**

-   The response must be valid JSON.
-   The `question` field must be present.
-   Options A, B, C, and D must all be present.
-   `correct_option` must identify one of the four options.
-   A detailed explanation must be provided.

The project guide requires a new question rather than a copied or
lightly reworded retrieved question (FR-29).

### 4.2 Human Review Flow

**Requirement mapping:** FR-11 and FR-12; related clarification AR-02.

1.  An MCQ is submitted to the LLM validation process.
2.  The LLM evaluates the subject, topic, and marked correct answer.
3.  The LLM may suggest corrections.
4.  The system stores the suggested corrections.
5.  The suggested corrections are made available for human review.
6.  A human reviewer inspects the original MCQ and the suggested
    changes.
7.  The approval, rejection, and recording process must be defined after
    mentor clarification.

**Important limitation:** The project requires human inspection of
suggested corrections. It does not yet specify the reviewer role,
approval controls, rejection behaviour, or how an approved correction
changes the stored question.

### 4.3 Flows not yet specified

The project guide and RTM do not define complete user journeys for a
question-browsing screen or validation-status dashboard. If either
proposed interface is approved, its flow should be added after the
expected user actions are clarified.

------------------------------------------------------------------------

## 5. Role-Permission Matrix

### 5.1 Current requirement status

The RTM lists **AR-01 -- User management** as pending clarification. It
specifically calls for the definition of user roles, authentication, and
permissions.

Therefore, the roles and permissions below are a preliminary design
proposal only. They are not confirmed requirements.

### 5.2 Proposed roles

  -----------------------------------------------------------------------
  Proposed role                       Description
  ----------------------------------- -----------------------------------
  General User                        Uses the MCQ generation interface.

  Human Reviewer                      Inspects LLM-suggested corrections.

  Administrator                       A possible role for managing
                                      application access and
                                      administrative operations; not
                                      specified in the project guide or
                                      RTM.
  -----------------------------------------------------------------------

### 5.3 Proposed permission matrix

  -----------------------------------------------------------------------
  Function          General User      Human Reviewer    Administrator
  ----------------- ----------------- ----------------- -----------------
  Access MCQ        Proposed: Yes     To confirm        To confirm
  generation                                            
  interface                                             

  Select subject    Proposed: Yes     To confirm        To confirm
  and topic                                             

  Submit generation Proposed: Yes     To confirm        To confirm
  request                                               

  View generated    Proposed: Yes     To confirm        To confirm
  MCQ                                                   

  Inspect suggested Not specified     Proposed: Yes     To confirm
  corrections                                           

  Approve or reject Not specified     Pending AR-02     Pending AR-02
  corrections                                           

  Manage user       Not specified     Not specified     Proposed; pending
  accounts                                              AR-01
  -----------------------------------------------------------------------

### 5.4 Access-control considerations

-   Confirm whether authentication is required.
-   Confirm which roles, if any, will exist.
-   Define permissions for each role before implementing role-based
    access control.
-   Define who can inspect, approve, or reject suggested corrections.
-   Do not treat the proposed administrator role or permissions as
    finalized until the mentor confirms them.

------------------------------------------------------------------------

## 6. Edge Cases

The following table separates the scenario from the proposed handling.
Where the project guide or RTM does not define exact behaviour, the
handling is marked as a proposal requiring confirmation.

### 6.1 Data Ingestion and LLM Validation

  -----------------------------------------------------------------------
  Edge case               Expected or proposed    Requirement /
                          handling                clarification
  ----------------------- ----------------------- -----------------------
  Dataset contains        Define duplicate        AR-04
  duplicate questions     detection and handling  
                          rules before ingestion. 

  Question has missing    Identify and handle     AR-04
  fields or invalid       incomplete records      
  options                 before validation or    
                          indexing.               

  LLM request fails       Record the failure and  AR-03
                          define a retry or       
                          recovery process.       

  LLM returns an invalid  Do not treat the        AR-03
  response                invalid response as a   
                          successful validation   
                          result; define failure  
                          handling.               

  LLM suggests a          Store the suggestion    FR-11, FR-12
  correction              and make it available   
                          for human review.       

  Suggested correction is Define how rejection    AR-02
  not accepted            and the original record 
                          are handled.            
  -----------------------------------------------------------------------

### 6.2 RAG Indexing and Vector Storage

  -----------------------------------------------------------------------
  Edge case               Expected or proposed    Requirement /
                          handling                clarification
  ----------------------- ----------------------- -----------------------
  MCQ is flagged or       Exclude it from the     FR-13, FR-19
  unreviewed              verified retrieval      
                          collection.             

  Embedding generation    Record the failure and  AR-12
  fails                   define a retry or       
                          recovery process.       

  Embedding dimensions    Prevent incompatible    Proposed technical
  are incompatible        vectors from being      handling
                          stored or used for      
                          retrieval.              

  Required metadata is    Define validation rules FR-18; AR-04
  missing                 before indexing so      
                          metadata filtering      
                          remains reliable.       

  Vector storage fails    Record the failure and  AR-12
                          do not treat the MCQ as 
                          successfully indexed.   
  -----------------------------------------------------------------------

### 6.3 RAG-Powered MCQ Generation

  -----------------------------------------------------------------------
  Edge case               Expected or proposed    Requirement /
                          handling                clarification
  ----------------------- ----------------------- -----------------------
  Subject is not selected Prevent submission of   Derived from FR-21
                          an incomplete request.  

  Topic is not selected   Prevent submission of   Derived from FR-22
                          an incomplete request.  

  Optional keyword is     Continue without the    FR-23
  empty                   optional keyword.       

  Fewer than three        Define a fallback that  AR-10
  relevant verified MCQs  uses only suitable      
  are available           available examples; do  
                          not force irrelevant    
                          examples into the       
                          context.                

  No relevant verified    Define whether          AR-10
  MCQs are retrieved      generation should stop  
                          or use another approved 
                          fallback.               

  LLM returns invalid     Reject or handle the    AR-08
  JSON                    invalid response and    
                          define recovery         
                          behaviour.              

  One or more options are Reject the response as  FR-33; JSON validation
  missing                 incomplete.             conditions

  `correct_option` does   Reject the response as  FR-33; JSON validation
  not identify A, B, C,   invalid.                conditions
  or D                                            

  Detailed explanation is Reject the response as  FR-33; JSON validation
  missing                 incomplete.             conditions

  Generated question      Define duplicate or     AR-11
  duplicates an existing  near-duplicate          
  question                detection and handling. 

  Generated medical       Define an appropriate   AR-09
  content is inaccurate   quality and             
                          factual-accuracy        
                          checking process.       

  Backend, database, or   Report and handle the   AR-12
  retrieval operation     failure without         
  fails                   presenting the          
                          operation as            
                          successful.             
  -----------------------------------------------------------------------

------------------------------------------------------------------------

## 7. Pending Clarifications

The following items must be discussed with the mentor before the
relevant behaviour is treated as finalized.

  -----------------------------------------------------------------------
  RTM ID                  Clarification needed    Impact on this
                                                  specification
  ----------------------- ----------------------- -----------------------
  AR-01                   Define user roles,      Final role-permission
                          authentication, and     matrix and access
                          permissions.            control.

  AR-02                   Define who reviews      Human Review flow and
                          corrections and how     reviewer permissions.
                          approval or rejection   
                          is recorded.            

  AR-03                   Define behaviour when   Validation failure
                          an LLM validation       handling.
                          request fails or        
                          returns invalid output. 

  AR-04                   Define handling of      Question and ingestion
                          missing explanations,   edge cases.
                          invalid options,        
                          duplicate questions,    
                          and incomplete records. 

  AR-08                   Define handling of      MCQ generation error
                          incomplete or invalid   handling.
                          generated JSON.         

  AR-09                   Define how generated    Generated MCQ quality
                          questions are checked   control.
                          for factual accuracy    
                          and answer consistency. 

  AR-10                   Define behaviour when   Retrieval fallback and
                          fewer than three        generation flow.
                          relevant verified MCQs  
                          are available.          

  AR-11                   Define how generated    Duplicate prevention.
                          questions are checked   
                          against existing        
                          questions.              

  AR-12                   Define how database,    System error handling.
                          embedding, and backend  
                          failures are reported   
                          and handled.            
  -----------------------------------------------------------------------

The proposed Question Viewing and Validation Status Viewing interface
areas also require confirmation if dedicated screens are expected.

------------------------------------------------------------------------

## 8. Conclusion

This specification identifies the user-facing functionality supported by
the project requirements, defines proposed module boundaries, documents
the MCQ generation and human review flows, and records preliminary
role-permission and edge-case handling.

The MCQ Generation Interface and human inspection of suggested
corrections are explicitly supported by the requirements. Question
Viewing and Validation Status Viewing are proposed interface areas
because the underlying data and status functions are specified, but
dedicated screens are not.

User roles, authentication, permissions, and the correction approval
workflow remain subject to mentor clarification. Proposed roles and
behaviours must not be treated as confirmed project scope until those
decisions are made.

This document should be updated when the pending clarification items are
resolved.
