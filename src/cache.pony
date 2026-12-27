use "collections"
use "json"

// Retain counters independently of worker lifetime, never prompts or responses.
class CacheStats
  let total: CacheUsage = CacheUsage
  let recent: Array[String] = Array[String]
  let chats: Map[String, CacheUsage] = Map[String, CacheUsage]

  fun ref record(id: String, usage: JsonObject) =>
    total.add(usage)
    if id == "" then return end
    try
      recent.delete(recent.find(id where predicate = {(a, b) => a == b })?)?
    else
      if recent.size() >= 256 then
        try chats.remove(recent.shift()?)? end
      end
      chats(id) = CacheUsage
    end
    recent.push(id)
    try chats(id)?.add(usage) end

  fun get(id: String): JsonObject =>
    if id == "" then total.json().update("scope", "server")
    else
      let data = try chats(id)?.json() else CacheUsage.json() end
      data.update("scope", "conversation")
    end

class CacheUsage
  var turns: I64 = 0
  var fresh: I64 = 0
  var reads: I64 = 0
  var writes: I64 = 0
  var short_writes: I64 = 0
  var long_writes: I64 = 0

  fun count(obj: JsonObject, key: String): I64 =>
    try (obj(key)? as I64).max(0) else 0 end

  fun ref add(usage: JsonObject) =>
    turns = turns + 1
    fresh = fresh + count(usage, "input_tokens")
    reads = reads + count(usage, "cache_read_input_tokens")
    let ttl = try usage("cache_creation")? as JsonObject else JsonObject end
    let short = count(ttl, "ephemeral_5m_input_tokens")
    let long = count(ttl, "ephemeral_1h_input_tokens")
    let created = if usage.contains("cache_creation_input_tokens") then
      count(usage, "cache_creation_input_tokens")
    else short + long end
    writes = writes + created
    if (short + long) <= created then
      short_writes = short_writes + short
      long_writes = long_writes + long
    end

  fun json(): JsonObject =>
    let total = fresh + reads + writes
    let ratio: JsonValue = if total > 0 then reads.f64() / total.f64() end
    JsonObject.update("completed_messages", turns)
      .update("input_tokens", fresh)
      .update("cache_read_input_tokens", reads)
      .update("cache_creation_input_tokens", writes)
      .update("total_input_tokens", total)
      .update("cache_hit_ratio", ratio)
      .update("cache_creation", JsonObject
        .update("ephemeral_5m_input_tokens", short_writes)
        .update("ephemeral_1h_input_tokens", long_writes)
        .update("unknown_ttl_input_tokens", (writes - short_writes) - long_writes))
