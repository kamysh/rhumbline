use "files"
use "net"

actor Main
  new create(env: Env) =>
    try
      let config = Config(env)?
      Server(config)
    else
      env.err.print("Usage: rhumbline [--config FILE] [/absolute/path/to/claude] [port | --https CERT KEY [port] | --socket PATH]")
      env.exitcode(2)
    end

class val Config
  let env: Env
  let executable: FilePath
  let http: String
  let https: String
  let socket_path: String
  let tls: (TLSContext | None)
  let authorization: String
  let child_env: Array[String] val
  let settings: Settings

  new val create(env': Env) ? =>
    env = env'
    let args = env.args.clone()
    if (args.size() > 1) and (args(1)? == "--config") then
      settings = Settings(env, args(2)?)?
      args.remove(1, 2)
    else
      settings = Settings(env, None)?
    end
    args.shift()?
    let path = if (args.size() > 0) and args(0)?.at("/") then args.shift()? else "" end
    executable = settings.executable(env, path)?
    var chain = settings.cert
    var key = settings.key
    if args.size() == 0 then
      socket_path = settings.unix_path(env)?
      https = settings.https
      http = settings.http
    elseif (args.size() == 3) or (args.size() == 4) then
      if args(0)? != "--https" then error end
      socket_path = ""
      http = ""
      https = if args.size() == 4 then args(3)? else "3456" end
      chain = args(1)?
      key = args(2)?
    elseif args.size() == 2 then
      if (args(0)? != "--socket") or not args(1)?.at("/") then error end
      socket_path = args(1)?
      http = ""
      https = ""
    else
      socket_path = ""
      if args.size() != 1 then error end
      http = args(0)?
      if http == "" then error end
      https = ""
    end
    for port in [http; https].values() do
      if (port != "") and (port.u16()?.string() != port) then error end
    end
    if (http != "") and (http != "0") and (http == https) then
      env.err.print("HTTP and HTTPS require different ports")
      error
    end
    if https == "" then tls = None else
      try tls = TLSContext(chain, key)? else
        env.err.print("Cannot load TLS certificate chain and matching unencrypted PEM key")
        error
      end
    end

    var token: String = ""
    let vars = recover iso Array[String] end
    let prefix = "RHUMBLINE_TOKEN="
    for entry in env.vars.values() do
      if entry.at("RHUMBLINE_IDLE_SECONDS=") then continue
      elseif entry.at(prefix) then
        token = entry.substring(prefix.size().isize())
      else
        vars.push(entry)
      end
    end
    if ((http != "") or (https != "")) and (token.size() == 0) then
      env.err.print("HTTP and HTTPS require RHUMBLINE_TOKEN")
      error
    end
    authorization = "Bearer " + token
    child_env = consume vars

class Listener is TCPListenNotify
  let server: Server
  let config: Config
  let sessions: Sessions
  let tls: (TLSContext | None)
  let port: String

  new iso create(server': Server, config': Config, sessions': Sessions,
    port': String, tls': (TLSContext | None)) =>
    server = server'
    config = config'
    sessions = sessions'
    port = port'
    tls = tls'

  fun ref listening(listener: TCPListener ref) =>
    let scheme = if tls is None then "http" else "https" end
    server.ready(scheme + "://127.0.0.1:" + listener.local_address().port().string())

  fun ref not_listening(listener: TCPListener ref) =>
    config.env.err.print("Cannot listen on 127.0.0.1:" + port)
    server.failed()

  fun ref connected(listener: TCPListener ref): TCPConnectionNotify iso^ =>
    match tls
    | let context: TLSContext => TLSNotify(context, config, sessions)
    else
      Client(config, sessions, HTTP)
    end
