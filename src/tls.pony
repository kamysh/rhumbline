use "net"
use "lib:rhumbssl"
use "lib:rhumbopenssl"
use "lib:rhumbcrypto"
use @rh_tls_context[Pointer[None]](chain: Pointer[U8] tag, key: Pointer[U8] tag)
use @SSL_CTX_free[None](ctx: Pointer[None] tag)
use @rh_tls_new[Pointer[None]](ctx: Pointer[None] tag)
use @rh_tls_feed[I32](ssl: Pointer[None], data: Pointer[U8] tag, len: I32)
use @rh_tls_read[I32](ssl: Pointer[None], data: Pointer[U8] tag, len: I32)
use @rh_tls_pending[USize](ssl: Pointer[None])
use @rh_tls_drain[I32](ssl: Pointer[None], data: Pointer[U8] tag, len: I32)
use @SSL_write[I32](ssl: Pointer[None], data: Pointer[U8] tag, len: I32)
use @SSL_shutdown[I32](ssl: Pointer[None])
use @SSL_free[None](ssl: Pointer[None])

class val TLSContext
  let handle: Pointer[None] tag

  new val create(chain: String, key: String) ? =>
    handle = @rh_tls_context(chain.cstring(), key.cstring())
    if handle.is_null() then error end

  fun _final() => @SSL_CTX_free(handle)

class TLSNotify is TCPConnectionNotify
  let context: TLSContext
  let config: Config
  let sessions: Sessions
  var stream: (TLSStream | None) = None

  new iso create(context': TLSContext, config': Config, sessions': Sessions) =>
    context = context'
    config = config'
    sessions = sessions'

  fun ref accepted(conn: TCPConnection ref) =>
    stream = TLSStream(conn, context, config, sessions)

  fun ref connect_failed(conn: TCPConnection ref) => None

  fun ref received(conn: TCPConnection ref, data: Array[U8] iso,
    times: USize): Bool
  =>
    match stream
    | let tls: TLSStream => tls.incoming(consume data)
    end
    true

  fun ref closed(conn: TCPConnection ref) =>
    match stream
    | let tls: TLSStream => tls.disconnected()
    end

// One actor serializes all operations on a single OpenSSL session.
actor TLSStream is Connection
  let wire: TCPConnection
  let client: Client
  let ssl: Pointer[None]
  var closed: Bool = false

  new create(wire': TCPConnection, context: TLSContext, config: Config,
    sessions: Sessions)
  =>
    wire = wire'
    client = Client(config, sessions, HTTPS)
    sessions.reading(this)
    ssl = @rh_tls_new(context.handle)
    if ssl.is_null() then close() end

  be incoming(data: Array[U8] iso) =>
    if closed then return end
    if @rh_tls_feed(ssl, data.cpointer(), data.size().i32()) != data.size().i32() then
      close()
      return
    end
    while not closed do
      let plain = recover iso Array[U8].init(0, 16384) end
      let n = @rh_tls_read(ssl, plain.cpointer(), plain.size().i32())
      if n == -1 then @SSL_shutdown(ssl) end
      if not drain() or (n < 0) then
        close()
        return
      end
      if n == 0 then return end
      plain.truncate(n.usize())
      client.receive(this, consume plain)
    end

  be write(data: ByteSeq) =>
    if closed or (data.size() == 0) then return end
    if (@SSL_write(ssl, data.cpointer(), data.size().i32()) != data.size().i32())
      or not drain()
    then
      close()
    end

  fun ref drain(): Bool =>
    let count = @rh_tls_pending(ssl)
    if count == 0 then return true end
    let encrypted = recover iso Array[U8].init(0, count) end
    if @rh_tls_drain(ssl, encrypted.cpointer(), count.i32()) != count.i32() then
      return false
    end
    wire.write(consume encrypted)
    true

  be dispose() =>
    if not closed then
      @SSL_shutdown(ssl)
      drain()
      close()
    end

  be disconnected() => close()

  fun ref close() =>
    if closed then return end
    closed = true
    @SSL_free(ssl)
    client.disconnected(this)
    wire.dispose()
