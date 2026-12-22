// Copyright (c) 2026 WSO2 LLC. (http://www.wso2.org).
//
// WSO2 Inc. licenses this file to you under the Apache License,
// Version 2.0 (the "License"); you may not use this file except
// in compliance with the License.
// You may obtain a copy of the License at
//
// http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing,
// software distributed under the License is distributed on an
// "AS IS" BASIS, WITHOUT WARRANTIES OR CONDITIONS OF ANY
// KIND, either express or implied.  See the License for the
// specific language governing permissions and limitations
// under the License.

import ballerina/ai;
import ballerina/ai.observe;
import ballerina/http;
import ballerina/test;
import ballerina/time;

// Streaming is exercised against both surfaces `chatAsStream`/`generateAsStream` support: the legacy
// (deployment-scoped, `api-version` query parameter) route and the v1 GA (`/v1`, deployment sent as `model`)
// route. Both mock resources (see `test_services.bal`) serve the same canned `getStreamingChunkEvents()` SSE
// sequence for any `stream: true` request, so the two providers are expected to observe identical results.
final OpenAiModelProvider legacyStreamingProvider =
    check new (SERVICE_URL, API_KEY, "gpt4streaming", API_VERSION);
final OpenAiModelProvider v1StreamingProvider =
    check new (SERVICE_URL_V1, API_KEY, "gpt4streaming");

// Drains a chunk stream into a list, so a test can assert over the whole sequence.
function collectChunks(stream<ai:ChatMessageChunk, ai:Error?> chunks) returns ai:ChatMessageChunk[]|ai:Error {
    ai:ChatMessageChunk[] collected = [];
    while true {
        record {|ai:ChatMessageChunk value;|}|ai:Error? next = chunks.next();
        if next is () {
            return collected;
        }
        if next is ai:Error {
            return next;
        }
        collected.push(next.value);
    }
}

// Concatenates every text fragment in a chunk sequence.
function joinContent(ai:ChatMessageChunk[] chunks) returns string {
    string text = "";
    foreach ai:ChatMessageChunk chunk in chunks {
        string? content = chunk.content;
        if content is string {
            text += content;
        }
    }
    return text;
}

// Concatenates every reasoning fragment in a chunk sequence.
function joinReasoning(ai:ChatMessageChunk[] chunks) returns string {
    string reasoning = "";
    foreach ai:ChatMessageChunk chunk in chunks {
        string? fragment = chunk.reasoning;
        if fragment is string {
            reasoning += fragment;
        }
    }
    return reasoning;
}

// Accumulates streamed tool-call fragments the way a consumer of `ai:ChatMessageChunk` is expected to: keyed by
// `index`, with id/name/argument fragments joined in arrival order.
function accumulateToolCalls(ai:ChatMessageChunk[] chunks) returns map<[string, string, string]> {
    map<[string, string, string]> accumulated = {};
    foreach ai:ChatMessageChunk chunk in chunks {
        ai:ToolCallChunk[]? toolCalls = chunk.toolCalls;
        if toolCalls is () {
            continue;
        }
        foreach ai:ToolCallChunk toolCall in toolCalls {
            string key = toolCall.index.toString();
            [string, string, string] entry = accumulated[key] ?: ["", "", ""];
            entry[0] += toolCall?.id ?: "";
            entry[1] += toolCall?.name ?: "";
            entry[2] += toolCall?.arguments ?: "";
            accumulated[key] = entry;
        }
    }
    return accumulated;
}

// Returns the finish reason of the last chunk that carries one.
function finalFinishReason(ai:ChatMessageChunk[] chunks) returns ai:FinishReason? {
    ai:FinishReason? finishReason = ();
    foreach ai:ChatMessageChunk chunk in chunks {
        ai:FinishReason? reason = chunk.finishReason;
        if reason is ai:FinishReason {
            finishReason = reason;
        }
    }
    return finishReason;
}

@test:Config
function testChatStreamLegacy() returns error? {
    check assertChatStream(legacyStreamingProvider);
}

@test:Config
function testChatStreamV1() returns error? {
    check assertChatStream(v1StreamingProvider);
}

function assertChatStream(OpenAiModelProvider provider) returns error? {
    stream<ai:ChatMessageChunk, ai:Error?> chunkStream =
        check provider->chatAsStream({role: ai:USER, content: "Say hello."});
    ai:ChatMessageChunk[] chunks = check collectChunks(chunkStream);

    test:assertEquals(joinContent(chunks), STREAMING_CONTENT_TEXT);
    // Reasoning ("thinking") fragments streamed via Azure's `reasoning_content` extension must be mapped onto
    // `reasoning`.
    test:assertEquals(joinReasoning(chunks), STREAMING_REASONING_TEXT);
    test:assertEquals(finalFinishReason(chunks), ai:STOP);
}

@test:Config
function testChatStreamCarriesResponseMetadataAndRoleOnEveryChunk() returns error? {
    stream<ai:ChatMessageChunk, ai:Error?> chunkStream =
        check legacyStreamingProvider->chatAsStream({role: ai:USER, content: "Say hello."});
    ai:ChatMessageChunk[] chunks = check collectChunks(chunkStream);

    test:assertTrue(chunks.length() > 0, "Expected at least one chunk");
    foreach ai:ChatMessageChunk chunk in chunks {
        test:assertEquals(chunk.role, ai:ASSISTANT, "Expected 'role' to be set on every chunk");
    }
}

@test:Config
function testGenerateStreamLegacy() returns error? {
    check assertGenerateStream(legacyStreamingProvider);
}

@test:Config
function testGenerateStreamV1() returns error? {
    check assertGenerateStream(v1StreamingProvider);
}

function assertGenerateStream(OpenAiModelProvider provider) returns error? {
    stream<string, ai:Error?> textStream = check provider->generateAsStream(`Say hello.`);

    string result = "";
    while true {
        record {|string value;|}|ai:Error? next = textStream.next();
        if next is () {
            break;
        }
        if next is ai:Error {
            test:assertFail("Unexpected error while reading the text stream: " + next.message());
        }
        result += next.value;
    }

    // Only the answer text is surfaced; reasoning fragments are not part of the
    // `string` stream that `generateAsStream` promises.
    test:assertEquals(result, STREAMING_CONTENT_TEXT);
}

// GPT-5-series deployments (`REASONING_DEPLOYMENT`, see `test_services.bal`) can reject a streaming Chat
// Completions request. `chatAsStream`/`generateAsStream` must surface Azure's own error message plus a hint
// pointing at `apiType = RESPONSES`, rather than an opaque "failed to open the SSE stream" error.

@test:Config
function testChatStreamRejectedForGpt5SeriesLegacy() returns error? {
    check assertChatStreamRejectedForGpt5Series(
        check new (SERVICE_URL, API_KEY, REASONING_DEPLOYMENT, API_VERSION));
}

@test:Config
function testChatStreamRejectedForGpt5SeriesV1() returns error? {
    check assertChatStreamRejectedForGpt5Series(check new (SERVICE_URL_V1, API_KEY, REASONING_DEPLOYMENT));
}

function assertChatStreamRejectedForGpt5Series(OpenAiModelProvider provider) returns error? {
    stream<ai:ChatMessageChunk, ai:Error?>|ai:Error result =
        provider->chatAsStream({role: ai:USER, content: "Say hello."});
    test:assertTrue(result is ai:Error, "Expected an error when streaming a rejected GPT-5-series deployment");

    string message = (<ai:Error>result).message();
    test:assertTrue(message.includes("Streaming is not supported for this model"),
            string `Azure's own error message was not surfaced: ${message}`);
    test:assertTrue(message.includes("apiType = RESPONSES"),
            string `expected a hint pointing at the Responses API: ${message}`);
}

// Drains a chunk stream, keeping the text that arrived and the error that ended it, if any.
function drainTextAndError(stream<ai:ChatMessageChunk, ai:Error?> chunks) returns [string, ai:Error?] {
    string text = "";
    while true {
        record {|ai:ChatMessageChunk value;|}|ai:Error? next = chunks.next();
        if next is () {
            return [text, ()];
        }
        if next is ai:Error {
            return [text, next];
        }
        text += next.value.content ?: "";
    }
}

// A throttled streaming request is a connection-level failure, like the same rejection on the non-streaming path,
// so retry and fallback logic keyed on `ai:LlmConnectionError` sees it. The deployment name mentions `gpt-5`,
// which must not make Azure's rate-limit rejection look like a refusal to stream over Chat Completions.
@test:Config
function testChatStreamThrottledRequestIsAConnectionErrorLegacy() returns error? {
    check assertThrottledStreamIsAConnectionError(
        check new (SERVICE_URL, API_KEY, THROTTLED_STREAM_DEPLOYMENT, API_VERSION));
}

@test:Config
function testChatStreamThrottledRequestIsAConnectionErrorV1() returns error? {
    check assertThrottledStreamIsAConnectionError(check new (SERVICE_URL_V1, API_KEY, THROTTLED_STREAM_DEPLOYMENT));
}

@test:Config
function testResponsesStreamThrottledRequestIsAConnectionError() returns error? {
    check assertThrottledStreamIsAConnectionError(
        check new (SERVICE_URL_V1, API_KEY, THROTTLED_STREAM_DEPLOYMENT, apiType = RESPONSES));
}

function assertThrottledStreamIsAConnectionError(OpenAiModelProvider provider) returns error? {
    stream<ai:ChatMessageChunk, ai:Error?>|ai:Error result =
        provider->chatAsStream({role: ai:USER, content: "Say hello."});
    test:assertTrue(result is ai:LlmConnectionError, "A throttled request must be an 'ai:LlmConnectionError'");
    string message = (<ai:Error>result).message();
    test:assertTrue(message.includes("429") && message.includes("rate limit"),
            string `Azure's own message was not surfaced: ${message}`);
    test:assertFalse(message.includes("apiType = RESPONSES"),
            string `a throttle must not be blamed on streaming support: ${message}`);
}

// The Responses hint belongs only to a 400 that names the `stream` parameter.
@test:Config
function testStreamingUnsupportedHintAppliesOnlyToTheKnownRejection() {
    test:assertTrue(isStreamingUnsupportedRejection(400, "Streaming is not supported for this model."));
    test:assertTrue(isStreamingUnsupportedRejection(400, "Unsupported value: 'stream' does not support true."));
    // Other 400s, and other statuses, have nothing to do with it.
    test:assertFalse(isStreamingUnsupportedRejection(400, "Unrecognized request argument supplied: stream_options"));
    test:assertFalse(isStreamingUnsupportedRejection(400, "Invalid value for 'temperature'."));
    test:assertFalse(isStreamingUnsupportedRejection(401, "Access denied due to invalid subscription key."));
    test:assertFalse(isStreamingUnsupportedRejection(404, "The API deployment for this resource does not exist."));
    test:assertFalse(isStreamingUnsupportedRejection(429, "Rate limit exceeded while streaming."));
    test:assertFalse(isStreamingUnsupportedRejection(500, "Stream processing failed."));
}

// `chatAsStream` asks for a reasoning summary alongside the effort (without one the Responses API streams no
// reasoning), but `generateAsStream` drops the reasoning, so it must not pay for a summary nobody reads.
@test:Config
function testResponsesChatAsStreamRequestsAReasoningSummary() returns error? {
    OpenAiModelProvider provider = check newResponsesStreamProvider(SERVICE_URL_V1, RESPONSES_STREAM_DEPLOYMENT);
    stream<ai:ChatMessageChunk, ai:Error?> chunkStream =
        check provider->chatAsStream({role: ai:USER, content: "Say hello."});
    _ = check collectChunks(chunkStream);
    json reasoning = getRecordedReasoning(RESPONSES_STREAM_DEPLOYMENT);
    test:assertTrue(reasoning is map<json> && reasoning["summary"] == "auto",
            string `chatAsStream must request a reasoning summary: ${reasoning.toJsonString()}`);
}

@test:Config
function testResponsesGenerateAsStreamDoesNotRequestAReasoningSummary() returns error? {
    OpenAiModelProvider provider = check newResponsesStreamProvider(SERVICE_URL_V1, RESPONSES_STREAM_DEPLOYMENT);
    stream<string, ai:Error?> textStream = check provider->generateAsStream(`Say hello.`);
    check from string _ in textStream
        do {
        };
    json reasoning = getRecordedReasoning(RESPONSES_STREAM_DEPLOYMENT);
    test:assertTrue(reasoning is map<json> && reasoning.hasKey("effort") && !reasoning.hasKey("summary"),
            string `generateAsStream must send the effort but no summary: ${reasoning.toJsonString()}`);
}

// A deployment or subscription that cannot have a reasoning summary rejects the request. The summary is a nicety,
// so `chatAsStream` repeats the request without it and the caller still gets the answer, as `chat` does.
@test:Config
function testResponsesChatAsStreamRetriesWithoutAReasoningSummaryWhenRejected() returns error? {
    OpenAiModelProvider provider =
        check newResponsesStreamProvider(SERVICE_URL_V1, RESPONSES_STREAM_SUMMARY_REJECTED_DEPLOYMENT);
    stream<ai:ChatMessageChunk, ai:Error?> chunkStream =
        check provider->chatAsStream({role: ai:USER, content: "Say hello."});
    ai:ChatMessageChunk[] chunks = check collectChunks(chunkStream);
    test:assertEquals(joinContent(chunks), STREAMING_CONTENT_TEXT);
    json reasoning = getRecordedReasoning(RESPONSES_STREAM_SUMMARY_REJECTED_DEPLOYMENT);
    test:assertTrue(reasoning is map<json> && !reasoning.hasKey("summary"), "The retry must not ask for a summary");
}

// Only a rejection about the summary is retried; any other 400 is the caller's to see.
@test:Config
function testResponsesChatAsStreamDoesNotRetryOtherBadRequests() returns error? {
    OpenAiModelProvider provider = check newResponsesStreamProvider(SERVICE_URL_V1, RESPONSES_STREAM_BAD_REQUEST_DEPLOYMENT);
    stream<ai:ChatMessageChunk, ai:Error?>|ai:Error result =
        provider->chatAsStream({role: ai:USER, content: "Say hello."});
    test:assertTrue(result is ai:Error, "An unrelated 400 must fail the call");
    test:assertTrue((<ai:Error>result).message().includes("Unsupported parameter"),
            string `Unexpected message: ${(<ai:Error>result).message()}`);
}

@test:Config
function testIsReasoningSummaryRejection() {
    test:assertTrue(isReasoningSummaryRejection(rejectionError(400, "reasoning summaries are not enabled.")));
    test:assertTrue(isReasoningSummaryRejection(rejectionError(400, "Unsupported value.", "reasoning.summary")));
    test:assertFalse(isReasoningSummaryRejection(rejectionError(400, "Unsupported parameter.")));
    // The status decides, not the message: a 500 quoting an upstream 400 about the summary is not a rejection of it.
    test:assertFalse(isReasoningSummaryRejection(rejectionError(500, "upstream returned HTTP 400 while preparing the summary")));
    // A named parameter other than the summary decides it too, even when the message mentions summaries.
    test:assertFalse(isReasoningSummaryRejection(rejectionError(400, "Invalid summary of the input", "input")));
}

@test:Config
function testStreamingHintOnlyForAStreamingRejection() {
    test:assertFalse(isStreamingUnsupportedRejection(400, "Invalid temperature for this streaming request"));
    test:assertTrue(isStreamingUnsupportedRejection(400, "Invalid value.", "stream"));
    test:assertFalse(isStreamingUnsupportedRejection(400, "Streaming is not supported for this model.", "temperature"));
}

// The error `postResponsesStream` returns for a rejected request: the HTTP error, carrying Azure's body, is the cause.
function rejectionError(int statusCode, string message, string? param = ()) returns ai:Error {
    StreamingRejection rejection = {statusCode, message, param, body: {'error: {message, param}}};
    return error ai:LlmConnectionError(message, toHttpStatusError(rejection, message));
}

// `response.completed` is the last event of a Responses stream. A server or proxy that keeps the connection open
// after it must not leave the caller waiting for the client timeout: the stream ends at the terminal event.
@test:Config
function testResponsesStreamEndsAtTheTerminalEventWithoutWaitingForTheServer() returns error? {
    OpenAiModelProvider provider =
        check newResponsesStreamProvider(SERVICE_URL_V1, RESPONSES_STREAM_HOLD_OPEN_DEPLOYMENT);
    stream<ai:ChatMessageChunk, ai:Error?> chunkStream =
        check provider->chatAsStream({role: ai:USER, content: "Say hello."});
    time:Utc startedAt = time:utcNow();
    ai:ChatMessageChunk[] chunks = check collectChunks(chunkStream);
    decimal seconds = time:utcDiffSeconds(time:utcNow(), startedAt);
    test:assertEquals(joinContent(chunks), STREAMING_CONTENT_TEXT);
    test:assertEquals(finalFinishReason(chunks), ai:STOP);
    test:assertTrue(seconds < 10d, string `The stream waited ${seconds}s for the server to close the connection`);
}

// A stream that ends with neither a finish reason nor `[DONE]` was cut short, so it must not be handed to the
// caller as a normal completion; the text that did arrive is still delivered first.
@test:Config
function testChatStreamTruncatedStreamIsAnErrorLegacy() returns error? {
    check assertTruncatedStreamIsAnError(check new (SERVICE_URL, API_KEY, TRUNCATED_STREAM_DEPLOYMENT, API_VERSION));
}

@test:Config
function testChatStreamTruncatedStreamIsAnErrorV1() returns error? {
    check assertTruncatedStreamIsAnError(check new (SERVICE_URL_V1, API_KEY, TRUNCATED_STREAM_DEPLOYMENT));
}

@test:Config
function testResponsesStreamTruncatedStreamIsAnError() returns error? {
    check assertTruncatedStreamIsAnError(
        check newResponsesStreamProvider(SERVICE_URL_V1, RESPONSES_STREAM_TRUNCATED_DEPLOYMENT));
}

// `[DONE]` before the response's terminal event ends a response that never finished: an error, not a completion.
@test:Config
function testResponsesStreamDoneBeforeTheTerminalEventIsAnError() returns error? {
    check assertTruncatedStreamIsAnError(
        check newResponsesStreamProvider(SERVICE_URL_V1, RESPONSES_STREAM_EARLY_DONE_DEPLOYMENT));
}

function assertTruncatedStreamIsAnError(OpenAiModelProvider provider) returns error? {
    stream<ai:ChatMessageChunk, ai:Error?> chunkStream =
        check provider->chatAsStream({role: ai:USER, content: "Say hello."});
    [string, ai:Error?] [text, failure] = drainTextAndError(chunkStream);
    test:assertEquals(text, "Partial", "The text received before the cut-off must still be delivered");
    test:assertTrue(failure is ai:LlmInvalidResponseError, "A truncated stream must fail, not look complete");
    test:assertTrue((<ai:Error>failure).message().includes("ended before the response was complete"),
            string `Unexpected message: ${(<ai:Error>failure).message()}`);
}

@test:Config
function testGenerateAsStreamTruncatedStreamIsAnError() returns error? {
    OpenAiModelProvider provider = check new (SERVICE_URL_V1, API_KEY, TRUNCATED_STREAM_DEPLOYMENT);
    stream<string, ai:Error?> textStream = check provider->generateAsStream(`Say hello.`);
    string[] fragments = [];
    ai:Error? failure = ();
    while true {
        record {|string value;|}|ai:Error? next = textStream.next();
        if next is () {
            break;
        }
        if next is ai:Error {
            failure = next;
            break;
        }
        fragments.push(next.value);
    }
    test:assertEquals(fragments, ["Partial"]);
    test:assertTrue(failure is ai:Error, "The truncation must be reported after the partial text");
}

// A plain-text frame must be reported with the text the server sent, not with the JSON parser's internal error
// name, and with the reason in the message: a query expression over the stream surfaces an error's cause.
@test:Config
function testChatStreamPlainTextFrameReportsThePayloadLegacy() returns error? {
    check assertPlainTextFrameReportsThePayload(
        check new (SERVICE_URL, API_KEY, PLAIN_TEXT_STREAM_DEPLOYMENT, API_VERSION));
}

@test:Config
function testChatStreamPlainTextFrameReportsThePayloadV1() returns error? {
    check assertPlainTextFrameReportsThePayload(check new (SERVICE_URL_V1, API_KEY, PLAIN_TEXT_STREAM_DEPLOYMENT));
}

@test:Config
function testResponsesStreamPlainTextFrameReportsThePayload() returns error? {
    check assertPlainTextFrameReportsThePayload(
        check newResponsesStreamProvider(SERVICE_URL_V1, RESPONSES_STREAM_PLAIN_TEXT_DEPLOYMENT));
}

function assertPlainTextFrameReportsThePayload(OpenAiModelProvider provider) returns error? {
    stream<ai:ChatMessageChunk, ai:Error?> chunkStream =
        check provider->chatAsStream({role: ai:USER, content: "Say hello."});
    [string, ai:Error?] [_, failure] = drainTextAndError(chunkStream);
    test:assertTrue(failure is ai:LlmInvalidResponseError, "A non-JSON frame is an invalid response");
    string message = (<ai:Error>failure).message();
    test:assertTrue(message.includes(PLAIN_TEXT_FRAME), string `The server's text must be in the message: ${message}`);
    test:assertFalse(message.includes("FromJsonStringError"), string `The parser's error name leaked: ${message}`);
    test:assertTrue((<ai:Error>failure).cause() is (), "The reason belongs in the message, not in a cause");
}

// A choice with no `delta` (Azure's content-filter annotation chunks) is well-formed and must not end the stream.
@test:Config
function testChatStreamToleratesAChoiceWithNoDeltaLegacy() returns error? {
    check assertNoDeltaChoiceIsTolerated(check new (SERVICE_URL, API_KEY, NO_DELTA_STREAM_DEPLOYMENT, API_VERSION));
}

@test:Config
function testChatStreamToleratesAChoiceWithNoDeltaV1() returns error? {
    check assertNoDeltaChoiceIsTolerated(check new (SERVICE_URL_V1, API_KEY, NO_DELTA_STREAM_DEPLOYMENT));
}

function assertNoDeltaChoiceIsTolerated(OpenAiModelProvider provider) returns error? {
    stream<ai:ChatMessageChunk, ai:Error?> chunkStream =
        check provider->chatAsStream({role: ai:USER, content: "Say hello."});
    ai:ChatMessageChunk[] chunks = check collectChunks(chunkStream);
    test:assertEquals(joinContent(chunks), "Hello world");
    test:assertEquals(finalFinishReason(chunks), ai:STOP);
}

// A connection failure (the client cannot even reach the endpoint) must surface as `ai:LlmConnectionError`.
@test:Config
function testChatStreamConnectionFailure() returns error? {
    OpenAiModelProvider provider = check new ("http://localhost:1", API_KEY, "gpt4streaming", API_VERSION);
    stream<ai:ChatMessageChunk, ai:Error?>|ai:Error result =
        provider->chatAsStream({role: ai:USER, content: "Say hello."});
    test:assertTrue(result is ai:Error, "Expected an error when the endpoint cannot be reached");
    test:assertTrue(result is ai:LlmConnectionError,
            string `expected an 'ai:LlmConnectionError', found: ${(<ai:Error>result).message()}`);
}

// ===== Chat Completions: tool calls, malformed chunks, and old api-versions =====

// Azure streams a tool call as a first fragment carrying id/type/name followed by argument-only fragments that
// send `id`/`type` as explicit JSON `null`. All of it must survive as a single accumulated tool call.
@test:Config
function testChatStreamToolCalls() returns error? {
    OpenAiModelProvider provider = check new (SERVICE_URL, API_KEY, TOOL_STREAM_DEPLOYMENT, API_VERSION);
    stream<ai:ChatMessageChunk, ai:Error?> chunkStream =
        check provider->chatAsStream({role: ai:USER, content: "Weather in Paris?"});
    ai:ChatMessageChunk[] chunks = check collectChunks(chunkStream);

    map<[string, string, string]> toolCalls = accumulateToolCalls(chunks);
    test:assertEquals(toolCalls.length(), 1, "all fragments must belong to the same tool call");
    [string, string, string] entry = toolCalls["0"] ?: ["", "", ""];
    test:assertEquals(entry[0], STREAMING_TOOL_CALL_ID);
    test:assertEquals(entry[1], PARALLEL_TOOL_NAME);
    test:assertEquals(entry[2], STREAMING_TOOL_ARGUMENTS);
    test:assertEquals(finalFinishReason(chunks), ai:TOOL_CALLS);
}

// A chunk that is not valid JSON must fail the stream. Skipping it would silently truncate the answer, which is
// indistinguishable to the caller from the model simply having stopped.
@test:Config
function testChatStreamMalformedChunkFailsStream() returns error? {
    OpenAiModelProvider provider = check new (SERVICE_URL, API_KEY, MALFORMED_STREAM_DEPLOYMENT, API_VERSION);
    stream<ai:ChatMessageChunk, ai:Error?> chunkStream =
        check provider->chatAsStream({role: ai:USER, content: "Say hello."});

    // The well-formed chunk before the malformed one is still delivered.
    record {|ai:ChatMessageChunk value;|}|ai:Error? first = chunkStream.next();
    test:assertTrue(first is record {|ai:ChatMessageChunk value;|}, "the first chunk must be delivered");

    record {|ai:ChatMessageChunk value;|}|ai:Error? second = chunkStream.next();
    test:assertTrue(second is ai:Error, "a malformed chunk must fail the stream, not be skipped");
    string message = (<ai:Error>second).message();
    test:assertTrue(message.includes("Invalid or malformed chunk"),
            string `unexpected error message: ${message}`);

    // Once terminated, the stream stays terminated instead of resuming reads.
    test:assertTrue(chunkStream.next() is (), "a terminated stream must not resume");
}

// `stream_options` only reached the Chat Completions schema in api-version 2024-08-01-preview. On an older
// legacy api-version it must be omitted, or Azure rejects the whole request. The mock asserts the wire shape;
// this test drives it and confirms the stream still works (without a usage chunk).
@test:Config
function testChatStreamOmitsStreamOptionsOnOldApiVersion() returns error? {
    OpenAiModelProvider provider = check new (SERVICE_URL, API_KEY, "gpt4streaming", OLD_API_VERSION);
    stream<ai:ChatMessageChunk, ai:Error?> chunkStream =
        check provider->chatAsStream({role: ai:USER, content: "Say hello."});
    ai:ChatMessageChunk[] chunks = check collectChunks(chunkStream);

    test:assertEquals(joinContent(chunks), STREAMING_CONTENT_TEXT);
}

// ===== Responses API streaming =====
//
// The Responses API streams `type`-discriminated lifecycle events rather than repeated deltas of one envelope,
// so it exercises an entirely separate iterator. Every scenario runs against both the legacy and the v1 GA
// surface, which serve identical canned event sequences.

@test:Config
function testResponsesChatStreamLegacy() returns error? {
    check assertResponsesChatStream(check newResponsesStreamProvider(SERVICE_URL, RESPONSES_STREAM_DEPLOYMENT));
}

@test:Config
function testResponsesChatStreamV1() returns error? {
    check assertResponsesChatStream(check newResponsesStreamProvider(SERVICE_URL_V1, RESPONSES_STREAM_DEPLOYMENT));
}

function assertResponsesChatStream(OpenAiModelProvider provider) returns error? {
    stream<ai:ChatMessageChunk, ai:Error?> chunkStream =
        check provider->chatAsStream({role: ai:USER, content: "Say hello."});
    ai:ChatMessageChunk[] chunks = check collectChunks(chunkStream);

    test:assertEquals(joinContent(chunks), STREAMING_CONTENT_TEXT);
    // Reasoning fragments arrive as `response.reasoning_summary_text.delta`, which Azure only sends when the
    // request asked for a reasoning summary.
    test:assertEquals(joinReasoning(chunks), STREAMING_REASONING_TEXT);
    test:assertEquals(finalFinishReason(chunks), ai:STOP);
    // Chunk shape parity with the Chat Completions surface: a stable id and the assistant role on every chunk.
    test:assertTrue(chunks.length() > 0, "Expected at least one chunk");
    test:assertEquals(chunks[0].id, RESPONSES_STREAM_ID, "chunks must carry the stream-wide response id");
    foreach ai:ChatMessageChunk chunk in chunks {
        test:assertEquals(chunk.role, ai:ASSISTANT, "Expected 'role' to be set on every chunk");
    }
}

@test:Config
function testResponsesChatStreamToolCallsLegacy() returns error? {
    check assertResponsesToolCallStream(
        check newResponsesStreamProvider(SERVICE_URL, RESPONSES_STREAM_TOOLS_DEPLOYMENT));
}

@test:Config
function testResponsesChatStreamToolCallsV1() returns error? {
    check assertResponsesToolCallStream(
        check newResponsesStreamProvider(SERVICE_URL_V1, RESPONSES_STREAM_TOOLS_DEPLOYMENT));
}

function assertResponsesToolCallStream(OpenAiModelProvider provider) returns error? {
    stream<ai:ChatMessageChunk, ai:Error?> chunkStream =
        check provider->chatAsStream({role: ai:USER, content: "Weather in Paris?"});
    ai:ChatMessageChunk[] chunks = check collectChunks(chunkStream);

    // The tool-call correlation id must be `call_id` (what a tool result is echoed back with), not the internal
    // `item_id` the delta events are keyed by.
    map<[string, string, string]> toolCalls = accumulateToolCalls(chunks);
    test:assertEquals(toolCalls.length(), 1, "all fragments must belong to the same tool call");
    [string, string, string] entry = toolCalls["0"] ?: ["", "", ""];
    test:assertEquals(entry[0], STREAMING_TOOL_CALL_ID);
    test:assertEquals(entry[1], PARALLEL_TOOL_NAME);
    test:assertEquals(entry[2], STREAMING_TOOL_ARGUMENTS);
    // The Responses API has no `tool_calls` finish reason of its own, but the normalized stream must report one
    // so a consumer can drive either API.
    test:assertEquals(finalFinishReason(chunks), ai:TOOL_CALLS);
}

// Hitting the output-token cap is an ordinary early stop, exactly as `finish_reason: "length"` is on the Chat
// Completions surface: the partial text must survive and the terminal chunk must report `LENGTH`, rather than
// the stream failing and discarding what the model did produce.
@test:Config
function testResponsesChatStreamIncompleteYieldsLengthFinishReason() returns error? {
    OpenAiModelProvider provider =
        check newResponsesStreamProvider(SERVICE_URL, RESPONSES_STREAM_INCOMPLETE_DEPLOYMENT);
    stream<ai:ChatMessageChunk, ai:Error?> chunkStream =
        check provider->chatAsStream({role: ai:USER, content: "Say hello."});
    ai:ChatMessageChunk[] chunks = check collectChunks(chunkStream);

    test:assertEquals(joinContent(chunks), STREAMING_CONTENT_TEXT, "partial output must survive an incomplete response");
    test:assertEquals(finalFinishReason(chunks), ai:LENGTH);
}

// A `response.failed` must surface Azure's own message. Its `code` here (`content_filter`) is outside the
// connector's closed error-code union, which is exactly the case that used to lose the message.
@test:Config
function testResponsesChatStreamFailedSurfacesAzureMessage() returns error? {
    OpenAiModelProvider provider =
        check newResponsesStreamProvider(SERVICE_URL, RESPONSES_STREAM_FAILED_DEPLOYMENT);
    stream<ai:ChatMessageChunk, ai:Error?> chunkStream =
        check provider->chatAsStream({role: ai:USER, content: "Say hello."});
    ai:ChatMessageChunk[]|ai:Error result = collectChunks(chunkStream);

    test:assertTrue(result is ai:Error, "a 'response.failed' event must fail the stream");
    test:assertEquals((<ai:Error>result).message(), RESPONSES_STREAM_FAILURE_MESSAGE);
}

// A top-level `error` event (a mid-stream rate limit, say) is distinct from a `response.failed` envelope and
// must also fail the stream with Azure's message.
@test:Config
function testResponsesChatStreamErrorEvent() returns error? {
    OpenAiModelProvider provider =
        check newResponsesStreamProvider(SERVICE_URL, RESPONSES_STREAM_ERROR_DEPLOYMENT);
    stream<ai:ChatMessageChunk, ai:Error?> chunkStream =
        check provider->chatAsStream({role: ai:USER, content: "Say hello."});
    ai:ChatMessageChunk[]|ai:Error result = collectChunks(chunkStream);

    test:assertTrue(result is ai:Error, "a top-level 'error' event must fail the stream");
    test:assertEquals((<ai:Error>result).message(), RESPONSES_STREAM_ERROR_MESSAGE);
}

// `generateAsStream` must work over the Responses surface too, projecting only the answer text - reasoning
// fragments are not part of the `string` stream it promises.
@test:Config
function testResponsesGenerateStream() returns error? {
    OpenAiModelProvider provider = check newResponsesStreamProvider(SERVICE_URL_V1, RESPONSES_STREAM_DEPLOYMENT);
    stream<string, ai:Error?> textStream = check provider->generateAsStream(`Say hello.`);

    string result = "";
    while true {
        record {|string value;|}|ai:Error? next = textStream.next();
        if next is () {
            break;
        }
        if next is ai:Error {
            test:assertFail("Unexpected error while reading the text stream: " + next.message());
        }
        result += next.value;
    }
    test:assertEquals(result, STREAMING_CONTENT_TEXT);
}

// A reasoning effort is set so the provider must ask for a reasoning summary alongside it; the mock asserts that
// pairing, and the text/reasoning assertions above confirm the deltas actually arrive.
function newResponsesStreamProvider(string serviceUrl, string deploymentId) returns OpenAiModelProvider|error =>
    serviceUrl == SERVICE_URL_V1
        ? new (serviceUrl, API_KEY, deploymentId, reasoningEffort = LOW, temperature = (), apiType = RESPONSES)
        : new (serviceUrl, API_KEY, deploymentId, API_VERSION, reasoningEffort = LOW, temperature = (),
                apiType = RESPONSES);

// Opens a chat stream; a remote call can't be an argument of another call.
function streamChat(OpenAiModelProvider provider, ai:ChatUserMessage message)
        returns stream<ai:ChatMessageChunk, ai:Error?>|ai:Error {
    stream<ai:ChatMessageChunk, ai:Error?>|ai:Error chunks = provider->chatAsStream(message);
    return chunks;
}

// Drains a chunk stream into its chunks and the error it ended with, if any.
function drainChunks(stream<ai:ChatMessageChunk, ai:Error?> chunks) returns [ai:ChatMessageChunk[], ai:Error?] {
    ai:ChatMessageChunk[] collected = [];
    while true {
        record {|ai:ChatMessageChunk value;|}|ai:Error? next = chunks.next();
        if next !is record {|ai:ChatMessageChunk value;|} {
            return [collected, next];
        }
        collected.push(next.value);
    }
}

// A text stream cut off at the token limit yields the text received, then ends with an error, on both APIs.
@test:Config {dataProvider: cutOffAnswerProviders}
function testGenerateAsStreamReportsACutOffAnswer(string api) returns error? {
    OpenAiModelProvider provider = api == "responses"
        ? check newResponsesStreamProvider(SERVICE_URL_V1, RESPONSES_STREAM_INCOMPLETE_DEPLOYMENT)
        : check new (SERVICE_URL_V1, API_KEY, LENGTH_STREAM_DEPLOYMENT);
    stream<string, ai:Error?> text = check provider->generateAsStream(`Say hello.`);
    string collected = "";
    ai:Error? failure = ();
    while true {
        record {|string value;|}|ai:Error? next = text.next();
        if next is () {
            break;
        }
        if next is ai:Error {
            failure = next;
            break;
        }
        collected += next.value;
    }
    test:assertEquals(collected, api == "responses" ? "Hello world" : "Partial");
    test:assertTrue(failure is ai:LlmInvalidGenerationError, "A cut-off answer must end with an error");
}

function cutOffAnswerProviders() returns map<[string]> => {"chat completions": ["chat"], "responses": ["responses"]};

// A finish reason this module doesn't know still ends the stream with a finish chunk, carrying `OTHER`; so does an
// incomplete Responses stream with an unknown reason.
@test:Config {dataProvider: unknownFinishReasonProviders}
function testUnknownFinishReasonMapsToOther(string api) returns error? {
    OpenAiModelProvider provider = api == "responses"
        ? check newResponsesStreamProvider(SERVICE_URL_V1, RESPONSES_STREAM_INCOMPLETE_UNKNOWN_DEPLOYMENT)
        : check new (SERVICE_URL_V1, API_KEY, NEW_REASON_STREAM_DEPLOYMENT);
    var [chunks, failure] = drainChunks(check streamChat(provider, {role: ai:USER, content: "Hi"}));
    test:assertEquals(failure, ());
    test:assertEquals(chunks[chunks.length() - 1]?.finishReason, ai:OTHER);
}

function unknownFinishReasonProviders() returns map<[string]> => {"chat completions": ["chat"], "responses": ["responses"]};

// A refusal isn't an answer: the stream ends with an error that carries it, on both APIs.
@test:Config {dataProvider: refusalStreamProviders}
function testStreamedRefusalEndsWithAnError(string api) returns error? {
    OpenAiModelProvider provider = api == "responses"
        ? check newResponsesStreamProvider(SERVICE_URL_V1, RESPONSES_STREAM_REFUSAL_DEPLOYMENT)
        : check new (SERVICE_URL_V1, API_KEY, REFUSAL_STREAM_DEPLOYMENT);
    var [_, failure] = drainChunks(check streamChat(provider, {role: ai:USER, content: "Do it"}));
    if failure !is ai:LlmInvalidResponseError {
        test:assertFail("Expected the refusal to end the stream with an error");
    }
    test:assertTrue(failure.message().includes("I can't help with that."), failure.message());
}

function refusalStreamProviders() returns map<[string]> => {"chat completions": ["chat"], "responses": ["responses"]};

// An error Azure sends mid-stream ends the stream with Azure's own message.
@test:Config
function testChatStreamErrorFrameReportsAzuresMessage() returns error? {
    OpenAiModelProvider provider = check new (SERVICE_URL_V1, API_KEY, ERROR_FRAME_STREAM_DEPLOYMENT);
    var [_, failure] = drainChunks(check streamChat(provider, {role: ai:USER, content: "Hi"}));
    if failure !is ai:LlmConnectionError {
        test:assertFail("Expected the error frame to end the stream");
    }
    test:assertTrue(failure.message().includes("Rate limit reached"), failure.message());
}

// Interleaved fragments of parallel tool calls keep their own index.
@test:Config
function testChatStreamParallelToolCalls() returns error? {
    OpenAiModelProvider provider = check new (SERVICE_URL_V1, API_KEY, PARALLEL_STREAM_DEPLOYMENT);
    var [chunks, failure] = drainChunks(check streamChat(provider, {role: ai:USER, content: "Weather?"}));
    test:assertEquals(failure, ());
    map<string> argumentsByIndex = {};
    map<string> idByIndex = {};
    foreach ai:ChatMessageChunk chunk in chunks {
        foreach ai:ToolCallChunk call in chunk?.toolCalls ?: [] {
            string key = call.index.toString();
            argumentsByIndex[key] = (argumentsByIndex[key] ?: "") + (call?.arguments ?: "");
            string? id = call?.id;
            if id is string {
                idByIndex[key] = id;
            }
        }
    }
    test:assertEquals(idByIndex, {"0": PARIS_CALL_ID, "1": TOKYO_CALL_ID});
    test:assertEquals(argumentsByIndex, {"0": "{\"city\":\"Paris\"}", "1": "{\"city\":\"Tokyo\"}"});
}

// A Responses function call without an item id is correlated by its output index, so it keeps its name and id.
@test:Config
function testResponsesStreamToolCallWithoutAnItemId() returns error? {
    OpenAiModelProvider provider = check newResponsesStreamProvider(SERVICE_URL_V1, RESPONSES_STREAM_NO_ITEM_ID_DEPLOYMENT);
    var [chunks, failure] = drainChunks(check streamChat(provider, {role: ai:USER, content: "Weather?"}));
    test:assertEquals(failure, ());
    ai:ToolCallChunk[] calls = [];
    foreach ai:ChatMessageChunk chunk in chunks {
        foreach ai:ToolCallChunk call in chunk?.toolCalls ?: [] {
            calls.push(call);
        }
    }
    test:assertEquals(calls.length(), 2);
    test:assertEquals(calls[0]?.name, PARALLEL_TOOL_NAME);
    test:assertEquals(calls[1].index, calls[0].index);
    // The terminal event's `output` is empty, but tool calls were streamed, so the finish reason says so.
    test:assertEquals(chunks[chunks.length() - 1]?.finishReason, ai:TOOL_CALLS);
}

// Once the answer and its finish reason are in, a connection reset before `[DONE]` doesn't fail it, and the
// connection is released.
@test:Config
function testChatStreamKeepsACompletedAnswerDespiteALateReset() returns error? {
    FailingAfterEventsStream sseSource = new (chatStreamEvents([{content: "Hello"}], "stop").slice(0, 2));
    stream<ai:ChatMessageChunk, ai:Error?> chunks = new (new AzureOpenAiChunkIterator(
            new stream<http:SseEvent, error?>(sseSource), observe:createChatSpan("gpt-4o")));
    var [collected, failure] = drainChunks(chunks);
    test:assertEquals(failure, ());
    test:assertEquals(collected[0]?.content, "Hello");
    test:assertTrue(sseSource.closed);
}

// Closing a stream early releases the connection, and closing it again does nothing.
@test:Config
function testChatStreamCloseReleasesTheConnectionOnce() returns error? {
    FailingAfterEventsStream sseSource = new (chatStreamEvents([{content: "Hello"}, {content: " world"}], "stop"));
    stream<ai:ChatMessageChunk, ai:Error?> chunks = new (new AzureOpenAiChunkIterator(
            new stream<http:SseEvent, error?>(sseSource), observe:createChatSpan("gpt-4o")));
    _ = check chunks.next();
    check chunks.close();
    test:assertTrue(sseSource.closed);
    check chunks.close();
    test:assertEquals(chunks.next(), ());
}

// Azure's opening content-filter chunk (empty id, no choices) is skipped, and the answer after it is intact.
@test:Config
function testChatStreamStartingWithAPromptFilterChunk() returns error? {
    OpenAiModelProvider provider = check new (SERVICE_URL_V1, API_KEY, PROMPT_FILTER_STREAM_DEPLOYMENT);
    var [chunks, failure] = drainChunks(check streamChat(provider, {role: ai:USER, content: "Hi"}));
    test:assertEquals(failure, ());
    test:assertEquals(chunks[0]?.content, "Hi");
    foreach ai:ChatMessageChunk chunk in chunks {
        test:assertEquals(chunk?.id, "chunk-1", "every chunk carries the real response id");
    }
}

// An error frame after the finish reason doesn't fail an answer that is already complete.
@test:Config
function testChatStreamKeepsACompletedAnswerDespiteALateErrorFrame() returns error? {
    OpenAiModelProvider provider = check new (SERVICE_URL_V1, API_KEY, LATE_ERROR_STREAM_DEPLOYMENT);
    var [chunks, failure] = drainChunks(check streamChat(provider, {role: ai:USER, content: "Hi"}));
    test:assertEquals(failure, ());
    test:assertEquals(chunks[0]?.content, "Hi");
}

// A refusal is reported even when the stream reaches `[DONE]` without a finish reason.
@test:Config
function testChatStreamRefusalWithoutAFinishReason() returns error? {
    OpenAiModelProvider provider = check new (SERVICE_URL_V1, API_KEY, REFUSAL_NO_FINISH_STREAM_DEPLOYMENT);
    var [_, failure] = drainChunks(check streamChat(provider, {role: ai:USER, content: "Do it"}));
    if failure !is ai:LlmInvalidResponseError {
        test:assertFail("Expected the refusal to end the stream with an error");
    }
    test:assertTrue(failure.message().includes("I can't help with that."), failure.message());
}

// A usage chunk with `null` token details still binds, so its counts aren't lost.
@test:Config
function testChatStreamUsageChunkWithNullDetails() returns error? {
    json usageChunk = {id: "chunk-1", choices: [], usage: {prompt_tokens: 5, completion_tokens: 3,
        completion_tokens_details: {audio_tokens: ()}, prompt_tokens_details: ()}};
    ChatCompletionChunk chunk = check usageChunk.cloneWithType();
    test:assertEquals(chunk?.usage?.prompt_tokens, 5);
    test:assertEquals(chunk?.usage?.completion_tokens, 3);
    OpenAiModelProvider provider = check new (SERVICE_URL_V1, API_KEY, NULL_USAGE_STREAM_DEPLOYMENT);
    var [_, failure] = drainChunks(check streamChat(provider, {role: ai:USER, content: "Hi"}));
    test:assertEquals(failure, ());
}

// A refusal is reported even when the connection closes before any finish reason or `[DONE]`, on both APIs.
@test:Config {dataProvider: refusalEofProviders}
function testRefusalBeforeTheStreamIsCutShort(string api) returns error? {
    OpenAiModelProvider provider = api == "responses"
        ? check newResponsesStreamProvider(SERVICE_URL_V1, RESPONSES_STREAM_REFUSAL_EOF_DEPLOYMENT)
        : check new (SERVICE_URL_V1, API_KEY, REFUSAL_EOF_STREAM_DEPLOYMENT);
    var [_, failure] = drainChunks(check streamChat(provider, {role: ai:USER, content: "Do it"}));
    if failure !is ai:LlmInvalidResponseError {
        test:assertFail("Expected the refusal to end the stream with an error");
    }
    test:assertTrue(failure.message().includes("I can't help with that."), failure.message());
}

function refusalEofProviders() returns map<[string]> => {"chat completions": ["chat"], "responses": ["responses"]};

// `[DONE]` without a finish reason ends an answer that never finished: an error, as on the Responses API.
@test:Config
function testChatStreamDoneWithoutAFinishReasonIsAnError() returns error? {
    OpenAiModelProvider provider = check new (SERVICE_URL_V1, API_KEY, DONE_NO_FINISH_STREAM_DEPLOYMENT);
    var [chunks, failure] = drainChunks(check streamChat(provider, {role: ai:USER, content: "Hi"}));
    test:assertEquals(chunks[0]?.content, "Partial");
    test:assertTrue(failure is ai:LlmInvalidResponseError, "A response cut short must end with an error");
}

// A Responses `error` event that nests its details keeps Azure's message.
@test:Config
function testResponsesStreamNestedErrorEvent() returns error? {
    OpenAiModelProvider provider = check newResponsesStreamProvider(SERVICE_URL_V1, RESPONSES_STREAM_NESTED_ERROR_DEPLOYMENT);
    var [_, failure] = drainChunks(check streamChat(provider, {role: ai:USER, content: "Hi"}));
    if failure !is ai:LlmConnectionError {
        test:assertFail("Expected the error event to end the stream");
    }
    test:assertTrue(failure.message().includes("Rate limit reached"), failure.message());
}

// With tracing on, both iterators collect the streamed answer for the span; the collection works and the stream
// still ends normally.
@test:Config
function testStreamOutputIsCollectedWhenTracing() returns error? {
    FailingAfterEventsStream chatSource = new ([...chatStreamEvents([
        {content: "Hi"},
        {tool_calls: [{index: 0, id: "call_1", 'type: "function", 'function: {name: "getWeather", arguments: "{\"city\":"}}]},
        {tool_calls: [{index: 0, 'function: {arguments: "\"Paris\"}"}}]}
    ], "tool_calls")]);
    stream<ai:ChatMessageChunk, ai:Error?> chatChunks = new (new AzureOpenAiChunkIterator(
            new stream<http:SseEvent, error?>(chatSource), observe:createChatSpan("gpt-4o"), true));
    var [chatCollected, chatFailure] = drainChunks(chatChunks);
    test:assertEquals(chatFailure, ());
    test:assertEquals(chatCollected.length(), 4);

    FailingAfterEventsStream responsesSource = new (toSseEvents([
        {'type: "response.output_text.delta", item_id: "msg_1", delta: "Hi"},
        {'type: "response.completed", response: {id: "resp_1", status: "completed", output: []}}
    ]));
    stream<ai:ChatMessageChunk, ai:Error?> responsesChunks = new (new ResponsesChunkIterator(
            new stream<http:SseEvent, error?>(responsesSource), observe:createChatSpan("gpt-4o"), true));
    var [responsesCollected, responsesFailure] = drainChunks(responsesChunks);
    test:assertEquals(responsesFailure, ());
    test:assertEquals(responsesCollected.length(), 2);
}

// The message recorded on the span: text joined, tool-call fragments merged by index, arguments parsed.
@test:Config
function testStreamedOutputMessage() {
    StreamedOutput output = {};
    collectOutput(output, {role: ai:ASSISTANT, content: "Checking "});
    collectOutput(output, {role: ai:ASSISTANT, content: "now."});
    collectOutput(output, {role: ai:ASSISTANT, toolCalls: [{index: 1, id: "call_b", name: "getTime", arguments: "{}"}]});
    collectOutput(output, {role: ai:ASSISTANT, toolCalls: [{index: 0, id: "call_a", name: "getWeather", arguments: "{\"city\":"}]});
    collectOutput(output, {role: ai:ASSISTANT, toolCalls: [{index: 0, arguments: "\"Paris\"}"}]});
    ai:ChatAssistantMessage? message = toOutputMessage(output);
    if message is () {
        test:assertFail("Expected an output message");
    }
    test:assertEquals(message.content, "Checking now.");
    test:assertEquals(message.toolCalls, [
        {name: "getWeather", id: "call_a", arguments: {city: "Paris"}},
        {name: "getTime", id: "call_b", arguments: {}}
    ]);

    StreamedOutput invalid = {};
    collectOutput(invalid, {role: ai:ASSISTANT, toolCalls: [{index: 0, id: "call_x", name: "f", arguments: "{not json"}]});
    test:assertEquals((toOutputMessage(invalid)?.toolCalls ?: [])[0].arguments, ());
    test:assertEquals(toOutputMessage({}), ());
}
