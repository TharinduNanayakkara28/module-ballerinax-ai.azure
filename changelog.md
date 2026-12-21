# Change Log

This file documents all significant changes made to the Ballerina Azure AI package across releases.

## [Unreleased]

### Added
- Stream responses from `azure:OpenAiModelProvider` with `chatAsStream` and `generateAsStream`, on the Chat
  Completions and the Responses API, on the legacy and the v1 GA surface
  - `chatAsStream` streams `ai:ChatMessageChunk` values: text, reasoning and tool-call fragments, and the finish
    reason on the last chunk. A finish reason this module doesn't know is reported as `ai:OTHER`
  - `generateAsStream` streams the answer text. An answer cut off at the token limit or by the content filter ends
    the stream with an `ai:LlmInvalidGenerationError`, and a refusal with an `ai:LlmInvalidResponseError`
  - A rejected streaming request returns an `ai:LlmConnectionError` with Azure's message, whose cause is the HTTP
    error carrying the status code and the retry headers. A Chat Completions deployment that refuses to stream
    gets a hint to use `apiType = RESPONSES`
  - With an API key, streaming requires an `https://` service URL; `http://` is accepted only for a loopback host
  - Each stream is traced with a chat span (`chatAsStream`) or a generate-content span (`generateAsStream`) that
    records the response id, the finish reason as Azure reported it, the token usage and, with tracing enabled,
    the streamed answer
- Run an agent as a Microsoft Foundry hosted agent over the Foundry Invocations protocol (HTTP)
  - `azure:FoundryListener` serves `POST /invocations`, the optional `GET /invocations/{invocationId}` and
    `POST /invocations/{invocationId}/cancel` routes and the `GET /readiness` probe, on the `PORT` environment
    variable or port 8088
  - `azure:FoundryInvocationService` holds only the agent logic; the listener resolves the session and invocation
    IDs, sets the platform response headers, classifies errors and stops gracefully
  - `azure:FoundryContext` gives a resource the session and invocation IDs, the platform request headers and the
    `FOUNDRY_*` environment variables
  - `resource function get readiness` is a required resource of a `FoundryInvocationService`; the listener
    serves `GET /readiness` (and `HEAD`) with it, and `()` gives the default `{"status":"healthy"}`
  - The compiler plugin validates the resources of a `FoundryInvocationService`
  - `azure:foundryPlatformHeaders` builds the platform headers (`x-agent-foundry-call-id`) to forward on outbound
    calls to Foundry platform services
  - An example, `foundry-hosted-agent`: an `ai:Agent` with Azure OpenAI and a Dockerfile
  - With Ballerina tracing enabled, the request span and the resource's span carry the reference's Foundry
    attributes (`microsoft.foundry`, the invocation and session IDs, the project and agent identity, and the
    error code of an error response)

### Changed
- [Update jackson to 2.18.11 to fix known vulnerabilities](https://github.com/ballerina-platform/ballerina-library/issues/9645)
- Move to Ballerina distribution 2201.14.1 and the `java25` platform. Version 1.6.0 requires Ballerina Swan Lake
  Update 14 (2201.14.x) or later
