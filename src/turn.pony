use "format"
use "process"

class Turn is ProcessNotify
  let conn: Connection
  let sessions: Sessions
  let id: String
  var spawned: Bool = false
  var remaining: USize = 8 * 1024 * 1024
  var started: Bool = false
  var closed: Bool = false

  new iso create(conn': Connection, sessions': Sessions, id': String) =>
    conn = conn'
    sessions = sessions'
    id = id'

  fun ref created(child: ProcessMonitor ref) => spawned = true

  fun ref begin_response() =>
    if not started then
      started = true
      conn.write("HTTP/1.1 200 OK\r\nContent-Type: application/x-ndjson\r\n" +
        "Rhumbline-Session: " + id + "\r\n" +
        "Transfer-Encoding: chunked\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n")
    end

  fun ref stdout(child: ProcessMonitor ref, data: Array[U8] iso) =>
    if closed or (data.size() == 0) then return end
    if data.size() > remaining then
      abort()
      child.dispose()
      return
    end
    remaining = remaining - data.size()
    sessions.progress(conn)
    begin_response()
    conn.write(Format.int[USize](data.size(), FormatHexBare) + "\r\n")
    conn.write(consume data)
    conn.write("\r\n")

  fun ref failed(child: ProcessMonitor ref, err: ProcessError) =>
    // Launch and wait failures do not produce a later dispose callback.
    if not spawned or (err.error_type is WaitpidError) then
      sessions.stopped(id, conn)
    else
      child.dispose()
    end
    abort()

  fun ref dispose(child: ProcessMonitor ref, status: ProcessExitStatus) =>
    sessions.stopped(id, conn)
    if closed then return end
    match status
    | let exited: Exited if exited.exit_code() == 0 =>
      begin_response()
      conn.write("0\r\n\r\n")
      closed = true
      conn.dispose()
    else
      abort()
    end

  fun ref abort() =>
    if closed then return end
    closed = true
    // After streaming starts, omit the terminal chunk so clients detect truncation.
    if not started then conn.write(ErrorResponse("502 Bad Gateway")) end
    conn.dispose()
