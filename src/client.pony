use "net"
use "collections"

primitive HTTP
primitive HTTPS
primitive UnixSocket
type Transport is (HTTP | HTTPS | UnixSocket)

interface tag Connection
  be write(data: ByteSeq)
  be dispose()

class Client is TCPConnectionNotify
  let config: Config
  let transport: Transport
  let request: String ref = String
  var body_start: USize = 0
  var length: USize = 0
  let sessions: Sessions
  var session: String = ""
  var handled: Bool = false
  var messages: Bool = false
  var stats: Bool = false
  var conversation: String = ""
  var expect_continue: Bool = false

  new iso create(config': Config, sessions': Sessions, transport': Transport) =>
    config = config'
    transport = transport'
    sessions = sessions'

  fun ref connect_failed(conn: TCPConnection ref) => None

  fun ref accepted(conn: TCPConnection ref) => sessions.reading(conn)

  fun ref received(conn: TCPConnection ref, data: Array[U8] iso,
    times: USize): Bool
  =>
    receive(conn, consume data)

  fun ref receive(conn: Connection, data: Array[U8] iso): Bool =>
    if handled then return true end
    let offset = request.size().max(3) - 3
    request.append(consume data)
    if body_start == 0 then
      let boundary = try request.find("\r\n\r\n", offset.isize())? else
        if request.size() > 8192 then reject(conn, "431 Headers Too Large") end
        return true
      end
      body_start = boundary.usize() + 4
      if body_start > 8192 then
        reject(conn, "431 Headers Too Large")
        return true
      end
      try
        let headers: String = request.substring(0, boundary)
        let status = parse_headers(headers)?
        if status != "" then
          reject(conn, status)
          return true
        end
        if expect_continue then conn.write("HTTP/1.1 100 Continue\r\n\r\n") end
      else
        reject(conn, "400 Bad Request")
        return true
      end
    end
    if request.size() > (body_start + length) then
      reject(conn, "400 Bad Request")
    elseif request.size() == (body_start + length) then
      handled = true
      if stats then
        sessions.stats(conn, conversation)
        return true
      end
      let resume = session != ""
      if not resume then
        try session = SessionID.generate(transport)? else
          reject(conn, "500 Internal Server Error")
          return true
        end
      end
      let body: String = request.substring(body_start.isize())
      if resume and not SessionID.belongs(session, transport) then
        reject(conn, "404 Not Found")
        return true
      end
      if messages then
        try
          let req = MessagesRequest(body, conversation)?
          sessions.messages(session, conn, req)
        else
          reject(conn, "400 Bad Request")
        end
      else
        sessions.start(session, resume, conn, body)
      end
    end
    true

  fun ref parse_headers(headers: String box): String ? =>
    let lines = headers.split_by("\r\n")
    let line0 = lines(0)?
    if line0 == "GET /v1/cache/stats HTTP/1.1" then
      stats = true
      messages = true
    elseif line0 != "POST /turn HTTP/1.1" then
      let parts = line0.split(" ")
      if (parts.size() != 3) or (parts(0)? != "POST") or
        (parts(1)?.split("?")(0)? != "/v1/messages") or
        (parts(2)? != "HTTP/1.1") then return "404 Not Found" end
      messages = true
    end
    var authorized = false
    let private_socket = transport is UnixSocket
    var has_length = false
    for i in Range(1, lines.size()) do
      let line = lines(i)?
      let colon = line.find(":")?
      let name: String = line.substring(0, colon).lower()
      let value: String ref = line.substring(colon + 1)
      value.strip(" \t")
      if name.contains(" ") or name.contains("\t") then error end
      match name
      | "rhumbline-conversation" if messages =>
        if (conversation != "") or (value.size() == 0) or (value.size() > 128) then error end
        conversation = value.clone()
      | "rhumbline-session" =>
        if messages or (session != "") then error end
        session = value.lower()
        if not SessionID.valid(session) then error end
      | "x-api-key" if messages and not private_socket =>
        if authorized or (("Bearer " + value) != config.authorization) then
          return "401 Unauthorized"
        end
        authorized = true
      | "authorization" if not private_socket =>
        if authorized or (value != config.authorization) then
          return "401 Unauthorized"
        end
        authorized = true
      | "content-length" =>
        if has_length then error end
        has_length = true
        length = value.usize()?
        if ((length == 0) != stats) or (length.string() != value) then error end
        let max: USize = if messages then 4194304 else 65536 end
        if length > max then return "413 Content Too Large" end
      | "transfer-encoding" => error
      | "expect" =>
        if stats or not messages or (value.lower() != "100-continue") then
          return "417 Expectation Failed"
        end
        expect_continue = true
      end
    end
    if not private_socket and not authorized then return "401 Unauthorized" end
    if not (stats or has_length) then return "411 Length Required" end
    ""

  fun ref reject(conn: Connection, status: String) =>
    handled = true
    sessions.finished(conn)
    if messages then
      conn.write(MessagesHTTP.failure(status))
    else
      conn.write(ErrorResponse(status))
    end
    conn.dispose()

  fun ref closed(conn: TCPConnection ref) =>
    disconnected(conn)

  fun ref disconnected(conn: Connection) =>
    sessions.finished(conn)
    if session != "" then sessions.cancel(session, conn) end

primitive ErrorResponse
  fun apply(status: String): String =>
    "HTTP/1.1 " + status + "\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
