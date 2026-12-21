// Copyright (c) 2025 WSO2 LLC (http://www.wso2.com).
//
// WSO2 LLC. licenses this file to you under the Apache License,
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
import ballerina/constraint;
import ballerina/data.jsondata;
import ballerina/http;
import ballerina/lang.array;
import ballerinax/azure.openai.chat;

type ResponseSchema record {|
    map<json> schema;
    boolean isOriginallyJsonObject = true;
|};

# A single content part of a Chat Completions message. `azure.openai.chat` only generates the text content
# part type, so the image and audio parts are defined here to match the Azure OpenAI wire format.
type DocumentContentPart TextContentPart|ImageContentPart|AudioContentPart;

type TextContentPart record {|
    readonly "text" 'type = "text";
    string text;
|};

type ImageContentPart record {|
    readonly "image_url" 'type = "image_url";
    record {|string url;|} image_url;
|};

type AudioContentPart record {|
    readonly "input_audio" 'type = "input_audio";
    record {|
        string format;
        string data;
    |} input_audio;
|};

// ===== Chat Completions request message shapes =====
// `azure.openai.chat:OpenAIChatCompletionRequestMessage` is an open record carrying only `role`, so the concrete
// per-role shapes are defined here. Each is a structural subtype of `OpenAIChatCompletionRequestMessage`.

type AzureChatUserMessage record {|
    "user" role = "user";
    string|DocumentContentPart[] content;
    string name?;
|};

type AzureChatSystemMessage record {|
    "system" role = "system";
    string content;
    string name?;
|};

type AzureChatAssistantMessage record {|
    "assistant" role = "assistant";
    string content?;
    AzureChatToolCall[] tool_calls?;
|};

type AzureChatToolMessage record {|
    "tool" role = "tool";
    string content;
    string tool_call_id;
|};

type AzureChatToolCall record {|
    string id;
    "function" 'type = "function";
    record {|string name; string arguments;|} 'function;
|};

# Extracts the (non-streaming) completion choices from a Chat Completions response.
#
# `chat:InlineResponse200` is a union of the non-streaming completion response and the streaming chunk response;
# this module never streams, so the choices are narrowed to the completion variant.
#
# + response - The Chat Completions response returned by the connector / raw client
# + return - The completion choices, or an `ai:Error` if a streaming response was received
isolated function getCompletionChoices(chat:InlineResponse200 response)
        returns chat:OpenAICreateChatCompletionResponseChoices[]|ai:Error {
    var choices = response.choices;
    if choices is chat:OpenAICreateChatCompletionResponseChoices[] {
        return choices;
    }
    return error ai:LlmInvalidResponseError("Streaming Chat Completions responses are not supported");
}

const JSON_CONVERSION_ERROR = "FromJsonStringError";
const CONVERSION_ERROR = "ConversionError";
const ERROR_MESSAGE = "Error occurred while attempting to parse the response from the " +
    "LLM as the expected type. Retrying and/or validating the prompt could fix the response.";
const RESULT = "result";
const GET_RESULTS_TOOL = "getResults";
const FUNCTION = "function";
const NO_RELEVANT_RESPONSE_FROM_THE_LLM = "No relevant response from the LLM";

isolated function generateJsonObjectSchema(map<json> schema) returns ResponseSchema {
    string[] supportedMetaDataFields = ["$schema", "$id", "$anchor", "$comment", "title", "description"];

    if schema["type"] == "object" {
        return {schema};
    }

    map<json> updatedSchema = map from var [key, value] in schema.entries()
        where supportedMetaDataFields.indexOf(key) is int
        select [key, value];

    updatedSchema["type"] = "object";
    map<json> content = map from var [key, value] in schema.entries()
        where supportedMetaDataFields.indexOf(key) !is int
        select [key, value];

    updatedSchema["properties"] = {[RESULT]: content};

    return {schema: updatedSchema, isOriginallyJsonObject: false};
}

isolated function parseResponseAsType(string resp,
        typedesc<anydata> expectedResponseTypedesc, boolean isOriginallyJsonObject) returns anydata|error {
    if !isOriginallyJsonObject {
        map<json> respContent = check resp.fromJsonStringWithType();
        anydata|error result = trap respContent[RESULT].fromJsonWithType(expectedResponseTypedesc);
        if result is error {
            return handleParseResponseError(result);
        }
        return result;
    }

    anydata|error result = resp.fromJsonStringWithType(expectedResponseTypedesc);
    if result is error {
        return handleParseResponseError(result);
    }
    return result;
}

isolated function getExpectedResponseSchema(typedesc<anydata> expectedResponseTypedesc) returns ResponseSchema|ai:Error {
    // Restricted at compile-time for now.
    typedesc<json> td = checkpanic expectedResponseTypedesc.ensureType();
    return generateJsonObjectSchema(check generateJsonSchemaForTypedescAsJson(td));
}

isolated function getGetResultsToolChoice() returns chat:OpenAIChatCompletionNamedToolChoice => {
    'type: FUNCTION,
    'function: {
        name: GET_RESULTS_TOOL
    }
};

isolated function getGetResultsTool(map<json> parameters) returns chat:OpenAIChatCompletionTool[]|ai:Error {
    map<json>|error toolParam = parameters.ensureType();
    if toolParam is error {
        return error("Error in generated schema: " + toolParam.message());
    }
    return [
        {
            'type: FUNCTION,
            'function: {
                name: GET_RESULTS_TOOL,
                parameters: toolParam,
                description: "Tool to call with the response from a large language model (LLM) for a user prompt."
            }
        }
    ];
}

isolated function generateChatCreationContent(ai:Prompt prompt) returns DocumentContentPart[]|ai:Error {
    string[] & readonly strings = prompt.strings;
    anydata[] insertions = prompt.insertions;
    DocumentContentPart[] contentParts = [];
    string accumulatedTextContent = "";

    if strings.length() > 0 {
        accumulatedTextContent += strings[0];
    }

    foreach int i in 0 ..< insertions.length() {
        anydata insertion = insertions[i];
        string str = strings[i + 1];

        if insertion is ai:Document|ai:Chunk {
            addTextContentPart(buildTextContentPart(accumulatedTextContent), contentParts);
            accumulatedTextContent = "";
            check addDocumentContentPart(insertion, contentParts);
        } else if insertion is (ai:Document|ai:Chunk)[] {
            addTextContentPart(buildTextContentPart(accumulatedTextContent), contentParts);
            accumulatedTextContent = "";
            foreach ai:Document|ai:Chunk doc in insertion {
                check addDocumentContentPart(doc, contentParts);
            }
        } else {
            accumulatedTextContent += insertion.toString();
        }
        accumulatedTextContent += str;
    }

    addTextContentPart(buildTextContentPart(accumulatedTextContent), contentParts);
    return contentParts;
}

isolated function addDocumentContentPart(ai:Document|ai:Chunk doc, DocumentContentPart[] contentParts) returns ai:Error? {
    if doc is ai:TextDocument|ai:TextChunk {
        return addTextContentPart(buildTextContentPart(doc.content), contentParts);
    } else if doc is ai:ImageDocument {
        return contentParts.push(check buildImageContentPart(doc));
    } else if doc is ai:AudioDocument {
        return contentParts.push(check buildAudioContentPart(doc));
    }
    return error ai:Error("Only text, image and audio documents are supported.");
}

isolated function addTextContentPart(TextContentPart? contentPart, DocumentContentPart[] contentParts) {
    if contentPart is TextContentPart {
        return contentParts.push(contentPart);
    }
}

isolated function buildTextContentPart(string content) returns TextContentPart? {
    if content.length() == 0 {
        return;
    }

    return {
        'type: "text",
        text: content
    };
}

isolated function buildImageContentPart(ai:ImageDocument doc) returns ImageContentPart|ai:Error =>
    {
    image_url: {
        url: check buildImageUrl(doc.content, doc.metadata?.mimeType)
    }
};

isolated function buildAudioContentPart(ai:AudioDocument doc) returns AudioContentPart|ai:Error {
    "mp3"|"wav"|error format = doc?.metadata["format"].ensureType();
    if format is error {
        return error(
            "Please specify the audio format in the 'format' field of the metadata; supported values are 'mp3' and 'wav'"
        );
    }

    ai:Url|byte[] content = doc.content;
    if content is ai:Url {
        return error("URL-based audio content is not supported at the moment.");
    }

    return {input_audio: {format, data: check getBase64EncodedString(content)}};
}

isolated function buildImageUrl(ai:Url|byte[] content, string? mimeType) returns string|ai:Error {
    if content is ai:Url {
        ai:Url|constraint:Error validationRes = constraint:validate(content);
        if validationRes is error {
            return error(validationRes.message(), validationRes.cause());
        }
        return content;
    }

    return string `data:${mimeType ?: "image/*"};base64,${check getBase64EncodedString(content)}`;
}

isolated function getBase64EncodedString(byte[] content) returns string|ai:Error {
    string|error binaryContent = array:toBase64(content);
    if binaryContent is error {
        return error("Failed to convert byte array to string: " + binaryContent.message() + ", " +
                        binaryContent.detail().toBalString());
    }
    return binaryContent;
}

isolated function handleParseResponseError(error chatResponseError) returns error {
    string message = chatResponseError.message();
    if message.includes(JSON_CONVERSION_ERROR) || message.includes(CONVERSION_ERROR) {
        return error(ERROR_MESSAGE, chatResponseError);
    }
    return chatResponseError;
}

// Azure added `max_completion_tokens` to the Chat Completions request schema (and made the o-series reject the
// legacy `max_tokens`) in api-version 2024-09-01-preview, alongside o1-preview/o1-mini support. It is absent from
// the 2024-08-01-preview Chat Completions schema, which only carries it on the Assistants run schemas.
// api-version values are date-prefixed (YYYY-MM-DD[-preview]) and therefore sort lexicographically, so a prefix
// comparison is a reliable "is this version >= threshold" test.
const string MAX_COMPLETION_TOKENS_MIN_API_VERSION = "2024-09-01";

# Decides whether a legacy (date-based) api-version accepts `max_completion_tokens`.
#
# + apiVersion - The date-based api-version (e.g. `2024-09-01-preview`)
# + return - `true` for api-versions `>= 2024-09-01`; `false` otherwise
isolated function usesMaxCompletionTokens(string apiVersion) returns boolean =>
    apiVersionAtLeast(apiVersion, MAX_COMPLETION_TOKENS_MIN_API_VERSION);

// Azure added `stream_options` (and with it `stream_options.include_usage`, the only way to get token usage on a
// streamed response) to the Chat Completions request schema in api-version 2024-08-01-preview. Older versions
// reject the whole request with "Unrecognized request argument supplied: stream_options", so on those the field
// must be omitted and the stream simply carries no usage chunk.
const string STREAM_OPTIONS_MIN_API_VERSION = "2024-08-01";

# Decides whether a legacy (date-based) api-version accepts `stream_options`.
#
# + apiVersion - The date-based api-version (e.g. `2024-08-01-preview`)
# + return - `true` for api-versions `>= 2024-08-01`; `false` otherwise
isolated function supportsStreamOptions(string apiVersion) returns boolean =>
    apiVersionAtLeast(apiVersion, STREAM_OPTIONS_MIN_API_VERSION);

# Compares a date-based api-version against a `YYYY-MM-DD` threshold. api-version values are date-prefixed
# (`YYYY-MM-DD[-preview]`) and therefore sort lexicographically, so a prefix comparison is a reliable
# "is this version >= threshold" test. A value too short to carry a date prefix is compared as-is, which puts
# any malformed/degenerate input below every threshold.
#
# + apiVersion - The date-based api-version to test
# + minApiVersion - The `YYYY-MM-DD` threshold
# + return - `true` when `apiVersion` is at or after the threshold
isolated function apiVersionAtLeast(string apiVersion, string minApiVersion) returns boolean {
    string datePrefix = apiVersion.length() >= 10 ? apiVersion.substring(0, 10) : apiVersion;
    return datePrefix >= minApiVersion;
}

# Sets the correct token-limit field on a Chat Completions request.
#
# GPT-5/o-series reasoning models reject the deprecated `max_tokens` and require `max_completion_tokens`. The v1
# GA surface always accepts `max_completion_tokens`; on the legacy surface it is accepted only from api-version
# `2024-09-01-preview` onward, so older versions fall back to `max_tokens`.
#
# + request - The Chat Completions request to mutate
# + maxTokens - The token limit value
# + useMaxCompletionTokens - `true` to send `max_completion_tokens`; `false` to send `max_tokens`
isolated function applyMaxTokens(chat:ChatCompletionsBody request, int maxTokens, boolean useMaxCompletionTokens) {
    if useMaxCompletionTokens {
        request.max_completion_tokens = maxTokens;
    } else {
        request.max_tokens = maxTokens;
    }
}

# Serializes a Chat Completions request for the legacy deployment-scoped route.
#
# The deployment is carried in the URL path on the legacy route, so a body-level `model` is dropped (both to
# avoid redundancy and to preserve the request shape used by earlier releases of this module).
#
# + request - The Chat Completions request (with the token-limit field already selected)
# + return - The wire body, or an `ai:Error` on serialization failure
isolated function buildLegacyChatBody(chat:ChatCompletionsBody request) returns map<json>|ai:Error {
    do {
        map<json> body = check jsondata:toJson(request).ensureType();
        if body.hasKey("model") {
            _ = body.remove("model");
        }
        return body;
    } on fail error e {
        return error ai:Error("Failed to build the Chat Completions request body", e);
    }
}

# Posts a prepared Chat Completions request to the configured surface.
#
# - **v1 GA** (`useV1` is `true`): `{serviceUrl}/chat/completions` is posted by the generated `chat:Client` with an
#   API key, or by the raw HTTP client with an `Authorization: Bearer` token when a credential is used.
#   `api-version` is only sent when the caller opted into `preview`/`v1` (`v1ApiVersion`).
# - **Legacy** (otherwise): the raw HTTP client posts
#   `POST {legacyBase}/deployments/{deploymentId}/chat/completions?api-version={apiVersion}` with the `api-key` or
#   `Authorization` header, where `legacyBase` is the resolved legacy base URL (see `resolveLegacyBase`).
#
# + chatClient - The generated Chat Completions connector for the v1 GA surface with an API key (`()` otherwise)
# + rawChatClient - The raw HTTP client for the legacy route, or for the v1 route with a credential (`()` otherwise)
# + useV1 - `true` to target the v1 GA surface; `false` for the legacy route
# + auth - The Azure OpenAI API key, or the Entra ID bearer authentication
# + deploymentId - The Azure deployment ID
# + apiVersion - The date-based `api-version` query value used on the legacy route
# + v1ApiVersion - The `preview`/`v1` api-version to forward on the v1 route, if any
# + request - The prepared Chat Completions request
# + return - The parsed Chat Completions response, or an `error` on failure
isolated function postChatCompletion(chat:Client? chatClient, http:Client? rawChatClient, boolean useV1,
        string|BearerAuth auth, string deploymentId, string? apiVersion, string? v1ApiVersion,
        chat:ChatCompletionsBody request) returns chat:InlineResponse200|error {
    if useV1 {
        if auth is string {
            chat:Client? llmClient = chatClient;
            if llmClient is () {
                return error("Chat Completions (v1) client is not initialized");
            }
            if v1ApiVersion is string {
                return llmClient->/chat/completions.post(request,
                        api\-version = <chat:AzureAIFoundryModelsApiVersion>v1ApiVersion);
            }
            return llmClient->/chat/completions.post(request);
        }
        http:Client? llmClient = rawChatClient;
        if llmClient is () {
            return error("Chat Completions (v1) client is not initialized");
        }
        // The same serialization as the generated connector.
        json body = jsondata:toJson(request);
        chat:InlineResponse200 result = check llmClient->post(v1Path("/chat/completions", v1ApiVersion), body,
                check authHeaders(auth));
        return result;
    }

    http:Client? llmClient = rawChatClient;
    if llmClient is () {
        return error("Chat Completions (legacy) client is not initialized");
    }
    map<json> body = check buildLegacyChatBody(request);
    chat:InlineResponse200 result = check llmClient->post(
            string `/deployments/${deploymentId}/chat/completions?api-version=${apiVersion ?: ""}`,
            body, check authHeaders(auth));
    return result;
}

# Serializes a Chat Completions request for the v1 GA route.
#
# Unlike the legacy route, the v1 GA surface carries the deployment as `model` in the body (there is no
# deployment path segment in the URL), so `model` is kept.
#
# + request - The Chat Completions request (with the token-limit field already selected)
# + return - The wire body, or an `ai:Error` on serialization failure
isolated function buildV1ChatBody(chat:ChatCompletionsBody request) returns map<json>|ai:Error {
    do {
        return check jsondata:toJson(request).ensureType();
    } on fail error e {
        return error ai:Error("Failed to build the Chat Completions request body", e);
    }
}

# Opens a streaming (`stream: true`) Chat Completions request against the configured surface and returns the raw
# Server-Sent Event stream.
#
# The generated `chat:Client` (used for the non-streaming v1 GA path) binds its response to a single value and
# cannot consume Server-Sent Events, so both surfaces stream through a raw HTTP client:
#
# - **v1 GA** (`useV1` is `true`): `streamClient` posts `{serviceUrl}/chat/completions` (`model` kept in the
#   body). `api-version` is only sent when the caller opted into `preview`/`v1` (`v1ApiVersion`).
# - **Legacy** (otherwise): `streamClient`, on the legacy base, posts
#   `{legacyBase}/deployments/{deploymentId}/chat/completions?api-version={apiVersion}`, `model` dropped from the
#   body.
#
# Both routes authenticate with `authHeaders(auth)` (`api-key` for a key, `Authorization: Bearer` for a credential)
# and set `stream: true` on the request before serializing it.
# `stream_options.include_usage` is added only where the target surface accepts it: always on v1 GA, and on the
# legacy surface only from api-version `2024-08-01-preview` onward. Older legacy api-versions reject the whole
# request with "Unrecognized request argument supplied: stream_options", so there the stream is opened without
# it and simply carries no usage chunk.
#
# + streamClient - The raw HTTP client for streaming, on the base of the selected surface
# + useV1 - `true` to target the v1 GA surface; `false` for the legacy route
# + auth - The API key, or the Entra ID bearer authentication, sent as the request's authentication headers
# + deploymentId - The Azure deployment ID
# + apiVersion - The date-based `api-version` used on the legacy route
# + v1ApiVersion - The `preview`/`v1` api-version to forward on the v1 route, if any
# + request - The prepared Chat Completions request
# + return - The opened Server-Sent Event stream, or an `ai:Error` on failure
isolated function postChatCompletionStream(http:Client streamClient, boolean useV1, string|BearerAuth auth,
        string deploymentId, string? apiVersion, string? v1ApiVersion, chat:ChatCompletionsBody request)
        returns stream<http:SseEvent, error?>|ai:Error {
    request.'stream = true;
    if useV1 || supportsStreamOptions(apiVersion ?: "") {
        request.stream_options = {include_usage: true};
    }

    map<string> headers = check authHeaders(auth);
    http:Response|error response;
    if useV1 {
        map<json> body = check buildV1ChatBody(request);
        response = streamClient->post(v1Path("/chat/completions", v1ApiVersion), body, headers);
    } else {
        map<json> body = check buildLegacyChatBody(request);
        string path = string `/deployments/${deploymentId}/chat/completions?api-version=${apiVersion ?: ""}`;
        response = streamClient->post(path, body, headers);
    }
    if response is error {
        return error ai:LlmConnectionError("Error while connecting to the model for streaming", response);
    }
    // A non-2xx status still binds to `http:Response` rather than erroring (the target type here is the raw
    // response, not a typed payload), so it must be checked explicitly before treating the body as an SSE
    // stream; otherwise `getSseEventStream()` fails on Azure's JSON error body with an opaque parse error that
    // hides what Azure actually rejected.
    if response.statusCode != http:STATUS_OK {
        // The same classification as the non-streaming path, so retry or fallback logic keyed on
        // `ai:LlmConnectionError` sees a throttle or a server error during streaming too.
        StreamingRejection rejection = readStreamingRejection(response);
        string message = buildStreamingRejectionMessage(deploymentId, rejection);
        return error ai:LlmConnectionError(message, toHttpStatusError(rejection, message));
    }
    stream<http:SseEvent, error?>|error sseStream = response.getSseEventStream();
    if sseStream is error {
        return error ai:Error("Failed to open the SSE stream from the model", sseStream);
    }
    return sseStream;
}

# What Azure said when it rejected a streaming request.
type StreamingRejection record {|
    # The HTTP status
    int statusCode;
    # Azure's own message: `error.message` of the JSON body, else the raw body, else the status
    string message;
    # The request parameter Azure names as the cause (`error.param`), if any
    string? param = ();
    # The response headers useful for retrying or reporting the failure (`Retry-After`, rate limits, request ids)
    map<string[]> headers = {};
    # Azure's error fields (`code`, `message`, `param`, `type`) when the body is Azure's JSON error, otherwise the
    # text, capped. A gateway's large body is not carried whole into the error.
    anydata body = ();
|};

# Reads a non-2xx Azure OpenAI response: its status and headers, and from its body Azure's message and the
# parameter it names, from the standard `{"error": {"message": ..., "param": ...}}` shape.
#
# The body is read exactly once, as text, and parsed from that string. Reading it as JSON first and falling back
# to `getTextPayload` does not work: the first accessor consumes the entity's data source, so once a non-JSON
# body has failed to parse the text fallback errors too and Azure's actual message is lost.
#
# + response - The non-2xx HTTP response
# + return - The rejection
isolated function readStreamingRejection(http:Response response) returns StreamingRejection {
    map<string[]> headers = {};
    foreach string name in response.getHeaderNames() {
        if !isReportedHeader(name) {
            continue;
        }
        string[]|http:HeaderNotFoundError values = response.getHeaders(name);
        if values is string[] {
            headers[name] = values;
        }
    }
    StreamingRejection rejection = {statusCode: response.statusCode, message: string `HTTP ${response.statusCode}`, headers};
    string|error text = response.getTextPayload();
    if text is error || text.trim().length() == 0 {
        return rejection;
    }
    string body = text.trim();
    json|error payload = body.fromJsonString();
    if payload is error {
        rejection.message = body;
        rejection.body = truncateForMessage(body);
        return rejection;
    }
    json|error message = payload.'error.message;
    rejection.message = message is string ? message : body;
    json|error param = payload.'error.param;
    rejection.param = param is string ? param : ();
    json|error code = payload.'error.code;
    json|error errorType = payload.'error.'type;
    rejection.body = message is string
        ? {'error: {message: truncateForMessage(message), param: rejection.param,
                code: code is string ? code : (), 'type: errorType is string ? errorType : ()}}
        : truncateForMessage(body);
    return rejection;
}

# Whether a response header is kept on a rejection: the ones retry logic and support use, and not, for example,
# `set-cookie`.
#
# + name - The header name
# + return - `true` to keep it
isolated function isReportedHeader(string name) returns boolean {
    string lower = name.toLowerAscii();
    return lower == "retry-after" || lower == "retry-after-ms" || lower.startsWith("x-ratelimit-")
        || lower == "x-request-id" || lower == "apim-request-id" || lower == "x-ms-request-id";
}

# Builds the HTTP error a rejected streaming request stands for, as the HTTP client reports one for a non-streaming
# request: `http:ClientRequestError` for a 4xx and `http:RemoteServerError` otherwise. It is the cause of the
# `ai:Error` returned, so retry logic can read the status and headers (for example `Retry-After`) the same way on
# both paths.
#
# + rejection - The rejection
# + message - The error message
# + return - The HTTP error
isolated function toHttpStatusError(StreamingRejection rejection, string message)
        returns http:ClientRequestError|http:RemoteServerError {
    if rejection.statusCode >= 400 && rejection.statusCode < 500 {
        return error http:ClientRequestError(message, statusCode = rejection.statusCode,
                headers = rejection.headers, body = rejection.body);
    }
    return error http:RemoteServerError(message, statusCode = rejection.statusCode,
            headers = rejection.headers, body = rejection.body);
}

# Builds a clear error message for a streaming Chat Completions request that Azure rejected (non-2xx response).
#
# Surfaces Azure's own message (capped, as a gateway can answer with a whole HTML page), and appends a hint
# pointing at the Responses API when Azure rejected streaming itself: the known case of a deployment that refuses
# to stream over Chat Completions while the Responses API surface streams it (GPT-5-series reasoning deployments).
#
# + deploymentId - The Azure deployment id that was streamed against
# + rejection - What Azure said
# + return - The composed error message
isolated function buildStreamingRejectionMessage(string deploymentId, StreamingRejection rejection) returns string {
    string message = string `Azure OpenAI rejected the streaming request for deployment '${deploymentId}' ` +
        string `(HTTP ${rejection.statusCode}): ${truncateForMessage(rejection.message)}`;
    if isStreamingUnsupportedRejection(rejection.statusCode, rejection.message, rejection.param) {
        message += ". This deployment may not support streaming via the Chat Completions API — set " +
            "apiType = RESPONSES to stream from it instead.";
    }
    return message;
}

# Tells whether a rejected streaming request is the known case of a deployment that refuses to stream over Chat
# Completions. Only a 400 about the `stream` parameter itself qualifies. When Azure names the rejected parameter,
# that decides it. Otherwise the message must say that streaming is unsupported, or quote `'stream'`: a message
# that merely mentions streaming (`Invalid temperature for this streaming request`) is about something else, and
# pointing the caller at `apiType = RESPONSES` then sends them after the wrong cause. A rejected `stream_options`
# is a different 400 (the api-version is too old) and gets no hint either.
#
# + statusCode - The HTTP status of the rejection
# + azureMessage - Azure's own message for the rejection
# + param - The parameter Azure names as the cause, if any
# + return - `true` when the Responses API hint applies
isolated function isStreamingUnsupportedRejection(int statusCode, string azureMessage, string? param = ())
        returns boolean {
    if statusCode != 400 {
        return false;
    }
    if param is string {
        return param == "stream";
    }
    string lower = azureMessage.toLowerAscii();
    if lower.includes("stream_options") {
        return false;
    }
    return lower.includes("'stream'") || (lower.includes("stream")
        && (lower.includes("not supported") || lower.includes("unsupported") || lower.includes("does not support")));
}

const MAX_ERROR_DATA_LENGTH = 200;

# Tells whether Azure rejected a streaming Responses request because it asked for a reasoning summary, which not
# every deployment or subscription can have. It is decided on the actual status and Azure's error fields, kept in
# the error's cause, not on the formatted message: a 500 can quote an upstream 400, and a 400 about another field
# can mention summaries. When Azure names the rejected parameter, it must be the summary.
#
# + err - The error from opening the stream
# + return - `true` for a 400 that rejects the requested reasoning summary
isolated function isReasoningSummaryRejection(ai:Error err) returns boolean {
    error? cause = err.cause();
    if cause !is http:ClientRequestError || cause.detail().statusCode != 400 {
        return false;
    }
    json body = cause.detail().body.toJson();
    json|error param = body.'error.param;
    if param is string {
        return param.toLowerAscii().includes("summary");
    }
    json|error message = body.'error.message;
    return message is string && message.toLowerAscii().includes("summar");
}

# Shortens event data for use inside an error message.
#
# + data - The event data
# + return - The data, trimmed and capped at `MAX_ERROR_DATA_LENGTH` characters
isolated function truncateForMessage(string data) returns string {
    string trimmed = data.trim();
    if trimmed.length() <= MAX_ERROR_DATA_LENGTH {
        return trimmed;
    }
    return trimmed.substring(0, MAX_ERROR_DATA_LENGTH) + "...";
}

# Builds the resource path of a v1 GA route posted through a raw HTTP client.
#
# + resourcePath - The route, e.g. `/chat/completions`
# + v1ApiVersion - The `preview`/`v1` api-version to forward, if any
# + return - The resource path, with `?api-version=...` only when `v1ApiVersion` is set
isolated function v1Path(string resourcePath, string? v1ApiVersion) returns string =>
    v1ApiVersion is string ? string `${resourcePath}?api-version=${v1ApiVersion}` : resourcePath;

# Generates a structured value from the LLM via the Chat Completions API (the `generate` method's chat path).
#
# + chatClient - The generated Chat Completions connector for the v1 GA surface with an API key (`()` otherwise)
# + rawChatClient - The raw HTTP client for the legacy route, or for the v1 route with a credential (`()` otherwise)
# + useV1 - `true` to target the v1 GA surface; `false` for the legacy route
# + auth - The Azure OpenAI API key, or the Entra ID bearer authentication
# + deploymentId - The Azure deployment ID (also sent as the `model` on the v1 route)
# + apiVersion - The date-based `api-version` used on the legacy route
# + v1ApiVersion - The `preview`/`v1` api-version forwarded on the v1 route, if any
# + temperature - The sampling temperature, if any
# + maxTokens - The maximum number of tokens to generate
# + reasoning - The reasoning effort, if any
# + prompt - The user prompt
# + expectedResponseTypedesc - The expected response type descriptor
# + return - The parsed response, or an `ai:Error`
isolated function generateLlmResponse(chat:Client? chatClient, http:Client? rawChatClient, boolean useV1,
        string|BearerAuth auth, string deploymentId, string? apiVersion, string? v1ApiVersion, decimal? temperature,
        int maxTokens, ReasoningEffort? reasoning, ai:Prompt prompt, typedesc<json> expectedResponseTypedesc)
        returns anydata|ai:Error {
    observe:GenerateContentSpan span = observe:createGenerateContentSpan(deploymentId);
    if temperature is decimal {
        span.addTemperature(temperature);
    }
    span.addProvider("azure.ai.openai");

    DocumentContentPart[] content;
    ResponseSchema responseSchema;
    chat:OpenAIChatCompletionTool[] tools;
    do {
        content = check generateChatCreationContent(prompt);
        responseSchema = check getExpectedResponseSchema(expectedResponseTypedesc);
        tools = check getGetResultsTool(responseSchema.schema);
    } on fail error err {
        span.close(err);
        return error ai:Error(err.message(), cause = err.cause(), detail = err.detail());
    }

    AzureChatUserMessage userMessage = {role: "user", content};
    chat:OpenAIChatCompletionRequestMessage[] messages = [userMessage];
    chat:ChatCompletionsBody request = {
        model: deploymentId,
        messages,
        tools,
        tool_choice: getGetResultsToolChoice()
    };
    if temperature is decimal {
        request.temperature = temperature;
    }
    if reasoning is ReasoningEffort {
        request.reasoning_effort = reasoning;
    }
    applyMaxTokens(request, maxTokens, useV1 || usesMaxCompletionTokens(apiVersion ?: ""));
    span.addInputMessages(messages.toJson());

    chat:InlineResponse200|error response = postChatCompletion(chatClient, rawChatClient, useV1, auth,
            deploymentId, apiVersion, v1ApiVersion, request);
    if response is error {
        ai:Error err = error("LLM call failed: " + response.message(), cause = response.cause(), detail = response.detail());
        span.close(err);
        return err;
    }

    span.addResponseId(response.id);
    chat:OpenAICompletionUsage? usage = response.usage;
    if usage is chat:OpenAICompletionUsage {
        span.addInputTokenCount(usage.prompt_tokens);
        span.addOutputTokenCount(usage.completion_tokens);
    }

    anydata|ai:Error result = ensureAnydataResult(response, expectedResponseTypedesc,
            responseSchema.isOriginallyJsonObject, span);
    if result is ai:Error {
        span.close(result);
        return result;
    }
    span.addOutputMessages(result.toJson());
    span.addOutputType(observe:JSON);
    span.close();
    return result;
}

isolated function ensureAnydataResult(chat:InlineResponse200 response,
        typedesc<json> expectedResponseTypedesc, boolean isOriginallyJsonObject,
        observe:GenerateContentSpan span) returns anydata|ai:Error {

    chat:OpenAICreateChatCompletionResponseChoices[] choices = check getCompletionChoices(response);
    if choices.length() == 0 {
        return error("No completion choices");
    }

    chat:OpenAICreateChatCompletionResponseChoices firstChoice = choices[0];
    span.addFinishReason(firstChoice.finish_reason);

    chat:OpenAIChatCompletionResponseMessage message = firstChoice.message;
    chat:OpenAIChatCompletionMessageToolCallsItem? toolCalls = message.tool_calls;
    if toolCalls is () || toolCalls.length() == 0 {
        return error(NO_RELEVANT_RESPONSE_FROM_THE_LLM);
    }

    chat:OpenAIChatCompletionMessageToolCall|chat:OpenAIChatCompletionMessageCustomToolCall firstToolCall = toolCalls[0];
    if firstToolCall !is chat:OpenAIChatCompletionMessageToolCall {
        return error(NO_RELEVANT_RESPONSE_FROM_THE_LLM);
    }

    map<json>|error arguments = firstToolCall.'function.arguments.fromJsonStringWithType();
    if arguments is error {
        return error(NO_RELEVANT_RESPONSE_FROM_THE_LLM);
    }

    anydata|error res = parseResponseAsType(arguments.toJsonString(), expectedResponseTypedesc, isOriginallyJsonObject);
    if res is error {
        return error ai:LlmInvalidGenerationError(string `Invalid value returned from the LLM Client, expected: '${
            expectedResponseTypedesc.toBalString()}', found '${res.toBalString()}'`);
    }

    anydata|error result = res.ensureType(expectedResponseTypedesc);

    if result is error {
        return error ai:LlmInvalidGenerationError(string `Invalid value returned from the LLM Client, expected: '${
            expectedResponseTypedesc.toBalString()}', found '${(typeof response).toBalString()}'`);
    }
    return result;
}

// ===== Connector / raw HTTP client configuration mappers =====

# Maps the module's `ConnectionConfig` to the `azure.openai.chat` connector configuration, injecting api-key auth.
#
# Azure api-key authentication is carried solely by the `api-key` header. No `authorization` value is supplied:
# sending an empty `Authorization` header makes API Management/WAF front ends reject the request with a 401.
#
# + apiKey - The Azure OpenAI API key
# + cc - The module connection configuration to map
# + return - The `azure.openai.chat` connector configuration
isolated function toChatConnectionConfig(string apiKey, ConnectionConfig cc) returns chat:ConnectionConfig => {
    auth: {api\-key: apiKey},
    httpVersion: cc.httpVersion,
    http1Settings: cc.http1Settings ?: {},
    http2Settings: cc.http2Settings ?: {},
    timeout: cc.timeout,
    forwarded: cc.forwarded,
    poolConfig: cc.poolConfig,
    cache: cc.cache ?: {},
    compression: cc.compression,
    circuitBreaker: cc.circuitBreaker,
    retryConfig: cc.retryConfig,
    responseLimits: cc.responseLimits ?: {},
    secureSocket: cc.secureSocket,
    proxy: cc.proxy,
    validation: cc.validation
};

# Maps the module's `ConnectionConfig` to a raw `http:ClientConfiguration` used for the legacy routes.
#
# `laxDataBinding` mirrors the generated connectors so real Azure responses bind identically on the legacy path.
#
# + cc - The module connection configuration to map
# + return - The raw HTTP client configuration
isolated function toRawHttpConfig(ConnectionConfig cc) returns http:ClientConfiguration => {
    httpVersion: cc.httpVersion,
    http1Settings: cc.http1Settings ?: {},
    http2Settings: cc.http2Settings ?: {},
    timeout: cc.timeout,
    forwarded: cc.forwarded,
    poolConfig: cc.poolConfig,
    cache: cc.cache ?: {},
    compression: cc.compression,
    circuitBreaker: cc.circuitBreaker,
    retryConfig: cc.retryConfig,
    responseLimits: cc.responseLimits ?: {},
    secureSocket: cc.secureSocket,
    proxy: cc.proxy,
    validation: cc.validation,
    laxDataBinding: true
};
