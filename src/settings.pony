use "files"
use @mkdir[I32](path: Pointer[U8] tag, mode: U32)
use @rh_settings[I32](path: Pointer[U8] tag, values: Pointer[U64] tag,
  cert: Pointer[U8] tag, key: Pointer[U8] tag, socket: Pointer[U8] tag,
  claude: Pointer[U8] tag, size: USize)
use @rh_executable[I32](path: Pointer[U8] tag)

class val Settings
  let claude: String
  let idle: U64
  let request: U64
  let tool: U64
  let read: U64
  let workers: USize
  let http: String
  let https: String
  let cert: String
  let key: String
  let socket_path: String
  let use_default_socket: Bool
  let home: String

  new val create(env: Env, explicit: (String | None)) ? =>
    var user_home = ""
    var xdg = ""
    var legacy: (U64 | None) = None
    for entry in env.vars.values() do
      if entry.at("HOME=") then user_home = entry.substring(5)
      elseif entry.at("XDG_CONFIG_HOME=") then xdg = entry.substring(16)
      elseif entry.at("RHUMBLINE_IDLE_SECONDS=") then
        legacy = entry.substring("RHUMBLINE_IDLE_SECONDS=".size().isize()).u64()?
      end
    end
    home = user_home
    let path: String = match explicit
    | let name: String => name
    else
      if xdg.at("/") then xdg + "/rhumbline/config.toml"
      elseif home.at("/") then home + "/.config/rhumbline/config.toml"
      else "" end
    end
    let values: Array[U64] =
      [3600; 300; U64.max_value(); 30; 16; U64.max_value(); U64.max_value(); 0]
    let chain = recover iso String(4096) end
    let pem = recover iso String(4096) end
    let socket = recover iso String(4096) end
    let cli = recover iso String(4096) end
    if (explicit isnt None) or (path != "") then
      let file = FilePath(FileAuth(env.root), path)
      if (explicit isnt None) or file.exists() then
        if not FileInfo(file)?.file then error end
        if @rh_settings(file.path.cstring(), values.cpointer(), chain.cpointer(),
          pem.cpointer(), socket.cpointer(), cli.cpointer(), 4096) == 0 then error end
      end
    end
    idle = match legacy
    | let n: U64 =>
      if n > 86400 then error end
      n
    else values(0)? end
    request = values(1)?
    tool = if values(2)? == U64.max_value() then idle else values(2)? end
    read = values(3)?
    workers = values(4)?.usize()
    http = if values(5)? == U64.max_value() then "" else values(5)?.string() end
    https = if values(6)? == U64.max_value() then "" else values(6)?.string() end
    chain.recalc()
    pem.recalc()
    socket.recalc()
    cli.recalc()
    claude = consume cli
    cert = consume chain
    key = consume pem
    socket_path = consume socket
    use_default_socket = (socket_path == "") and
      ((values(7)? == 1) or ((http == "") and (https == "")))

  fun executable(env: Env, override_path: String): FilePath ? =>
    let auth = FileAuth(env.root)
    let explicit = if override_path != "" then override_path else claude end
    if explicit != "" then
      let file = FilePath(auth, explicit)
      if @rh_executable(file.path.cstring()) == 1 then return file end
      env.err.print("Claude executable missing or not executable: " + explicit)
      error
    end
    for entry in env.vars.values() do
      if entry.at("PATH=") then
        for dir in entry.substring(5).split(":").values() do
          if dir == "" then continue end
          let file = FilePath(auth, dir + "/claude")
          if @rh_executable(file.path.cstring()) == 1 then return file end
        end
      end
    end
    env.err.print("Cannot find claude on PATH. Set claude in config.toml to its absolute path.")
    error

  fun unix_path(env: Env): String ? =>
    if not use_default_socket then return socket_path end
    if not home.at("/") then
      env.err.print("Set HOME or specify an absolute Unix socket path")
      error
    end
    let auth = FileAuth(env.root)
    let dir: String = home + "/.local/run/rhumbline"
    // Create missing directories privately. The listener verifies ownership
    // and permissions on the socket directory before binding.
    for path in [as String: home + "/.local"; home + "/.local/run"; dir].values() do
      if (@mkdir(path.cstring(), 0x1c0) != 0) and
        not FilePath(auth, path).exists() then
        env.err.print("Cannot create " + path)
        error
      end
    end
    dir + "/agent.sock"
