use "json"
use "collections"
use "duplex"

// Only the in-process SDK server can receive calls. It has no executor.
// The CLI and HTTP client may send their halves of a call in either order.
class ToolRelay
  let calls: Map[String, JsonObject] = Map[String, JsonObject]
  let results: Map[String, JsonObject] = Map[String, JsonObject]
  let child: ProcessMonitor
  let schemas: JsonArray

  new create(child': ProcessMonitor, req': MessagesRequest) =>
    child = child'
    schemas = req'.tools
    if schemas.size() > 0 then
      child.write(Encode(JsonObject.update("type", "control_request")
        .update("request_id", "init").update("request", JsonObject
        .update("subtype", "initialize")
        .update("sdkMcpServers", JsonArray.push("rhumbline")))) + "\n")
    end

  fun ref control(obj: JsonObject) ? =>
    let request = obj("request")? as JsonObject
    match request("subtype")?
    | "can_use_tool" =>
      let server = request("mcp_server")? as JsonObject
      if ((server("source")? as String) != "sdk") or
        ((server("name")? as String) != "rhumbline") then error end
      ToolName(schemas, request("tool_name")? as String)?
      respond(obj, JsonObject.update("behavior", "allow")
        .update("updatedInput", request("input")?))?
    | "mcp_message" =>
      if (request("server_name")? as String) != "rhumbline" then error end
      let msg = request("message")? as JsonObject
      if not msg.contains("id") then respond(obj, JsonObject)?; return end
      match msg("method")?
      | "initialize" =>
        reply(obj, JsonObject.update("protocolVersion", "2025-06-18")
          .update("capabilities", JsonObject.update("tools", JsonObject))
          .update("serverInfo", JsonObject.update("name", "rhumbline")
          .update("version", "1")))?
      | "tools/list" => reply(obj, JsonObject.update("tools", schemas))?
      | "ping" => reply(obj, JsonObject)?
      | "tools/call" =>
        let params = msg("params")? as JsonObject
        let id = (params("_meta")? as JsonObject)("claudecode/toolUseId")? as String
        if calls.contains(id) then error end
        calls(id) = obj
        deliver(id)?
      else error
      end
    else error
    end

  fun ref resume(items: JsonArray) ? =>
    for item in items.values() do
      let block = item as JsonObject
      let id = block("tool_use_id")? as String
      let content = match block.get_or_else("content", "")
      | let text: String =>
        JsonArray.push(JsonObject.update("type", "text").update("text", text))
      | let parts: JsonArray => parts
      else error
      end
      results(id) = JsonObject.update("content", content)
        .update("isError", block.get_or_else("is_error", false) as Bool)
      deliver(id)?
    end

  fun ref deliver(id: String) ? =>
    if calls.contains(id) and results.contains(id) then
      reply(calls.remove(id)?._2, results.remove(id)?._2)?
    end

  fun reply(obj: JsonObject, result: JsonObject) ? =>
    let msg = (obj("request")? as JsonObject)("message")? as JsonObject
    respond(obj, JsonObject.update("mcp_response", JsonObject
      .update("jsonrpc", "2.0").update("id", msg("id")?).update("result", result)))?

  fun respond(obj: JsonObject, body: JsonObject) ? =>
    child.write(Encode(JsonObject.update("type", "control_response")
      .update("response", JsonObject.update("subtype", "success")
      .update("request_id", obj("request_id")?).update("response", body))) + "\n")
