use "json"

primitive MessagesHTTP
  fun json(status: String, obj: JsonObject): String =>
    let data = Encode(obj)
    "HTTP/1.1 " + status + "\r\nContent-Type: application/json\r\n" +
      "Cache-Control: no-store\r\nConnection: close\r\nContent-Length: " +
      data.size().string() + "\r\n\r\n" + data

  fun problem(status: String): JsonObject =>
    let kind = if status.at("401") then "authentication_error"
      elseif status.at("5") then "api_error"
      elseif status.at("413") then "request_too_large"
      else "invalid_request_error" end
    JsonObject.update("type", "error").update("error",
      JsonObject.update("type", kind).update("message", status))

  fun failure(status: String): String => json(status, problem(status))

class MessagesResponse
  let conn: Connection
  let req: MessagesRequest
  let fragment: String ref = String
  var message: JsonObject = JsonObject
  var content: JsonArray = JsonArray
  var block: JsonObject = JsonObject
  var kind: String = ""
  var started: Bool = false
  var ending: Bool = false
  var complete: Bool = false

  new create(conn': Connection, req': MessagesRequest) =>
    conn = conn'
    req = req'

  fun ref event(frame: JsonObject) ? =>
    let name = frame("type")? as String
    if not started then
      if name != "message_start" then error end
      message = (frame("message")? as JsonObject).update("model", req.model)
      started = true
      if req.stream then
        conn.write("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n" +
          "Cache-Control: no-store\r\nConnection: close\r\n\r\n")
        emit(name, frame.update("message", message))
      end
      return
    end
    if ending then
      if name != "message_stop" then error end
      if req.stream then emit(name, frame)
      else conn.write(MessagesHTTP.json("200 OK", message.update("content", content)))
      end
      complete = true
      conn.dispose()
      return
    end
    if name == "message_delta" then
      if (kind != "") or (content.size() == 0) then error end
      let delta = frame("delta")? as JsonObject
      let reason = delta("stop_reason")? as String
      var usage = message("usage")? as JsonObject
      for (k, v) in (frame("usage")? as JsonObject).pairs() do
        usage = usage.update(k, v)
      end
      message = message.update("usage", usage).update("stop_reason", reason)
        .update("stop_sequence", delta.get_or_else("stop_sequence", None))
      ending = true
      // gptel reads usage only from the final delta. Counts are cumulative.
      emit(name, frame.update("usage", usage))
      return
    end
    if (frame("index")? as I64) != content.size().i64() then error end
    match name
    | "content_block_start" if kind == "" =>
      block = frame("content_block")? as JsonObject
      kind = block("type")? as String
      fragment.clear()
      match kind
      | "text" => fragment.append(block("text")? as String)
      | "thinking" => fragment.append(block("thinking")? as String)
      | "redacted_thinking" => None
      | "tool_use" =>
        block = block.update("name", ToolName(req.tools, block("name")? as String)?)
      else error
      end
      emit(name, frame.update("content_block", block))
      return
    | "content_block_delta" =>
      let delta = frame("delta")? as JsonObject
      match delta("type")?
      | "text_delta" if kind == "text" => fragment.append(delta("text")? as String)
      | "input_json_delta" if kind == "tool_use" =>
        fragment.append(delta("partial_json")? as String)
      | "thinking_delta" if kind == "thinking" =>
        fragment.append(delta("thinking")? as String)
      | "signature_delta" if kind == "thinking" =>
        block = block.update("signature", delta("signature")? as String)
      else error
      end
    | "content_block_stop" if kind != "" =>
      let value: String = fragment.clone()
      match kind
      | "text" | "thinking" => block = block.update(kind, value)
      | "tool_use" if value != "" =>
        block = block.update("input", JsonParser.parse(value) as JsonObject)
      end
      content = content.push(block)
      kind = ""
    else error
    end
    emit(name, frame)

  fun emit(name: String, frame: JsonObject) =>
    if req.stream then
      conn.write("event: " + name + "\ndata: " + Encode(frame) + "\n\n")
    end

  fun abort(status: String = "502 Bad Gateway") =>
    if complete then return end
    if started and req.stream then
      emit("error", MessagesHTTP.problem(status))
    else
      conn.write(MessagesHTTP.failure(status))
    end
    conn.dispose()
