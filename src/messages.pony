use "json"
use "collections"

primitive Encode
  fun apply(value: (JsonObject | JsonArray)): String =>
    value.print()

class val MessagesRequest
  let model: String
  let conversation: String
  let stream: Bool
  let messages: JsonArray
  let history: JsonArray
  let previous: String
  let latest: JsonValue
  let system: String
  let limit: I64
  let tools: JsonArray

  new val create(body: String, conversation': String) ? =>
    conversation = conversation'
    let req = JsonParser.parse(body) as JsonObject
    model = req("model")? as String
    _name(model, 128)?
    stream = req.get_or_else("stream", false) as Bool
    limit = req("max_tokens")? as I64
    if limit <= 0 then error end
    let instructions = recover iso String end
    match req.get_or_else("system", "")
    | let s: String => instructions.append(s)
    | let parts: JsonArray =>
      for part in parts.values() do
        instructions.append(_text(part as JsonObject)?)
        instructions.append("\n")
      end
    else error
    end

    var schemas = JsonArray
    let names = Set[String]
    for entry in (req.get_or_else("tools", JsonArray) as JsonArray).values() do
      let tool = entry as JsonObject
      let name = tool("name")? as String
      _name(name, 64)?
      if names.contains(name) then error end
      names.set(name)
      let schema = tool("input_schema")? as JsonObject
      schemas = schemas.push(JsonObject.update("name", name)
        .update("description", tool.get_or_else("description", "") as String)
        .update("inputSchema", schema))
    end
    let choice = req.get_or_else("tool_choice",
      JsonObject.update("type", "auto")) as JsonObject
    match choice("type")?
    | "auto" => None
    | "none" => schemas = JsonArray
    | "any" if schemas.size() > 0 => instructions.append("\nCall a provided tool.")
    | "tool" =>
      let name = choice("name")? as String
      if not names.contains(name) then error end
      instructions.append("\nCall mcp__rhumbline__" + name + ".")
    else error
    end
    tools = schemas
    system = consume instructions
    if (system.size() > 100000) or system.contains("\x00") or
      (Encode(tools).size() > 100000) then error end

    messages = req("messages")? as JsonArray
    let calls = Set[String]
    var last = ""
    for item in messages.values() do
      let msg = item as JsonObject
      last = msg("role")? as String
      if (last != "user") and (last != "assistant") then error end
      if (last == "assistant") and (calls.size() != 0) then error end
      match msg("content")?
      | let s: String => if s.size() == 0 then error end
      | let blocks: JsonArray =>
        if blocks.size() == 0 then error end
        for value in blocks.values() do
          let block = value as JsonObject
          match block("type")?
          | "text" => _text(block)?
          | "thinking" if last == "assistant" => block("thinking")? as String
          | "redacted_thinking" if last == "assistant" => block("data")? as String
          | "tool_use" if last == "assistant" =>
            let id = block("id")? as String
            if calls.contains(id) then error end
            calls.set(id)
            _name(block("name")? as String, 64)?
            block("input")? as JsonObject
          | "tool_result" if last == "user" =>
            let id = block("tool_use_id")? as String
            if not calls.contains(id) then error end
            calls.unset(id)
            match block.get_or_else("content", "")
            | let s: String => None
            | let parts: JsonArray =>
              for part in parts.values() do _text(part as JsonObject)? end
            else error
            end
          else error
          end
        end
      else error
      end
      if (last == "user") and (calls.size() != 0) then error end
    end
    if last != "user" then error end
    var normalized = JsonArray
    for entry in messages.values() do
      normalized = normalized.push(History.normalize(entry as JsonObject)?)
    end
    history = normalized
    previous = Encode(history.pop()?._1)
    latest = (messages(messages.size() - 1)? as JsonObject)("content")?

  fun prompt(): String =>
    // Multiple user envelopes trigger multiple generations on a cold start.
    if messages.size() == 1 then return History.envelope(latest) end
    History.envelope("Continue this conversation. Answer the last user message only. " +
      "Prior tool results refer to client tools by ID.\n" + Encode(messages))

  fun compatible(other: MessagesRequest): Bool =>
    (conversation == other.conversation) and
      (model == other.model) and (system == other.system) and (limit == other.limit)
      and (Encode(tools) == Encode(other.tools))


  fun tag _text(block: JsonObject): String ? =>
    if (block("type")? as String) != "text" then error end
    block("text")? as String

  fun tag _name(s: String, max: USize) ? =>
    if (s.size() == 0) or (s.size() > max) or s.at("-") then error end
    for c in s.values() do
      if not (((c >= 'a') and (c <= 'z')) or ((c >= 'A') and (c <= 'Z')) or
        ((c >= '0') and (c <= '9')) or (c == '_') or (c == '-')) then error end
    end

  fun configure(args: Array[String] ref, vars: Array[String] ref) =>
    args.append(["--input-format"; "stream-json"; "--tools"; ""
      "--strict-mcp-config"; "--disable-slash-commands"; "--no-session-persistence"
      "--model"; model; "--permission-prompt-tool"; "stdio"])
    if system != "" then args.push("--system-prompt=" + system) end
    vars.push("CLAUDE_CODE_MAX_OUTPUT_TOKENS=" + limit.string())
    if tools.size() > 0 then vars.push("ENABLE_TOOL_SEARCH=false") end

primitive History
  fun envelope(content: JsonValue): String =>
    let msg = JsonObject.update("role", "user").update("content", content)
    Encode(JsonObject.update("type", "user").update("message", msg)
      .update("parent_tool_use_id", None).update("session_id", "")) + "\n"

  fun normalize(msg: JsonObject): JsonObject ? =>
    var blocks = JsonArray
    match msg("content")?
    | let s: String =>
      blocks = blocks.push(JsonObject.update("type", "text").update("text", s))
    | let items: JsonArray =>
      for item in items.values() do
        blocks = blocks.push((item as JsonObject).remove("cache_control"))
      end
    else error
    end
    JsonObject.update("role", msg("role")?).update("content", blocks)

primitive ToolName
  fun apply(tools: JsonArray, raw: String): String ? =>
    for value in tools.values() do
      let name = (value as JsonObject)("name")? as String
      if raw == ("mcp__rhumbline__" + name) then return name end
    end
    error
