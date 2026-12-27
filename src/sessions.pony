use "backpressure"
use "collections"
use "process"
use "time"
use @getentropy[I32](buffer: Pointer[U8] tag, length: USize)

primitive SessionID
  fun valid(id: String box): Bool =>
    if id.size() != 36 then return false end
    var i: USize = 0
    for c in id.values() do
      match i
      | 8 | 13 | 18 | 23 =>
        if c != '-' then return false end
      else
        if not (((c >= '0') and (c <= '9')) or
          ((c >= 'a') and (c <= 'f'))) then return false end
      end
      i = i + 1
    end
    true

  // Reserve two random bits of the UUID for the transport. Claude persists
  // /turn by UUID in the same directory, even across bridge restarts.
  fun variant(transport: Transport): U8 =>
    match transport
    | HTTP => 0x80
    | HTTPS => 0x90
    | UnixSocket => 0xa0
    end

  fun belongs(id: String, transport: Transport): Bool =>
    try id(19)? == "0123456789abcdef"((variant(transport) >> 4).usize())?
    else false end

  fun generate(transport: Transport): String ? =>
    let bytes = Array[U8].init(0, 16)
    if @getentropy(bytes.cpointer(), bytes.size()) != 0 then error end
    // RFC 9562 UUIDv4 version and variant.
    bytes(6)? = (bytes(6)? and 0x0f) or 0x40
    bytes(8)? = (bytes(8)? and 0x0f) or variant(transport)
    let hex = "0123456789abcdef"
    let id = recover iso String(36) end
    for (i, byte) in bytes.pairs() do
      match i
      | 4 | 6 | 8 | 10 => id.push('-')
      end
      id.push(hex((byte >> 4).usize())?)
      id.push(hex((byte and 0xf).usize())?)
    end
    consume id

// Only live turns are recorded. The CLI owns the durable conversation.
actor Sessions
  let config: Config
  let active: Map[String, (Connection, ProcessMonitor)] =
    Map[String, (Connection, ProcessMonitor)]

  let pool: Pool
  let timers: Timers = Timers
  let deadlines: MapIs[Connection, (Timer tag, (ProcessMonitor | None))] =
    MapIs[Connection, (Timer tag, (ProcessMonitor | None))]
  var closing: Bool = false

  new create(config': Config) =>
    config = config'
    pool = Pool(config')

  be messages(id: String, conn: Connection, req: MessagesRequest) =>
    if disarm(conn) then pool.request(id, conn, req) end

  be shutdown() =>
    closing = true
    for conn in deadlines.keys() do conn.dispose() end
    for (_, child) in active.values() do child.dispose() end
    timers.dispose()
    deadlines.clear()
    pool.shutdown()

  be stats(conn: Connection, conversation: String) =>
    if disarm(conn) then pool.stats(conn, conversation) end

  be reading(conn: Connection) =>
    if closing then conn.dispose() else arm(conn, config.settings.read, None) end

  be finished(conn: Connection) => disarm(conn)

  fun ref arm(conn: Connection, seconds: U64, child: (ProcessMonitor | None)) =>
    let timer = Timer(ConnectionExpiry(this, conn), seconds * 1_000_000_000)
    deadlines(conn) = (timer, child)
    timers(consume timer)

  fun ref disarm(conn: Connection): Bool =>
    try
      timers.cancel(deadlines.remove(conn)?._2._1)
      true
    else false end

  be expire(conn: Connection, timer: Timer tag) =>
    try
      (let current, let child) = deadlines(conn)?
      if current isnt timer then return end
      deadlines.remove(conn)?
      match child
      | let cli: ProcessMonitor => cli.dispose()
      else conn.dispose()
      end
    end

  be progress(conn: Connection) =>
    try
      let child = deadlines(conn)?._2 as ProcessMonitor
      if disarm(conn) then arm(conn, config.settings.request, child) end
    end

  be start(id: String, resume: Bool, conn: Connection, prompt: String) =>
    if not disarm(conn) then return end
    if active.contains(id) then
      conn.write(ErrorResponse("409 Conflict"))
      conn.dispose()
      return
    end
    let root = config.env.root
    let path = config.executable.path
    let mode = if resume then "--resume" else "--session-id" end
    let args: Array[String] val = recover val
      [path; "-p"; "--verbose"; "--output-format"; "stream-json"
       "--include-partial-messages"; mode; id]
    end
    let child = ProcessMonitor(StartProcessAuth(root),
      ApplyReleaseBackpressureAuth(root), Turn(conn, this, id),
      config.executable, args, config.child_env)
    active(id) = (conn, child)
    arm(conn, config.settings.request, child)
    child.write(prompt)
    child.done_writing()

  be cancel(id: String, conn: Connection) =>
    try
      (let owner, let child) = active(id)?
      if owner is conn then child.dispose() end
    else
      pool.cancel(id, conn)
    end

  be stopped(id: String, conn: Connection) =>
    disarm(conn)
    try
      if active(id)?._1 is conn then active.remove(id)? end
    end

class ConnectionExpiry is TimerNotify
  let sessions: Sessions
  let conn: Connection

  new iso create(sessions': Sessions, conn': Connection) =>
    sessions = sessions'
    conn = conn'

  fun ref apply(timer: Timer, count: U64): Bool =>
    sessions.expire(conn, timer)
    false
