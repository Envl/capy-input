-- Screen words for schemas that supply their own candidate spellings.
local activity = require("screen_words")
local M = {}

-- Store one completion per prefix. Visible words take precedence over recent
-- ones, then shorter completions win. Snapshot row order is unspecified.
local function insert(index, key, row)
  local old = index[key]
  if not old or row.rank > old.rank or (row.rank == old.rank and
      (#row.word < #old.word or (#row.word == #old.word and row.word < old.word))) then
    index[key] = row
  end
end

local function index_prefixes(index, key, row, minimum, omit_full_word)
  local length = utf8.len(key)
  if not length then return end
  local last = omit_full_word and length - 1 or length
  for i = minimum, last do
    local boundary = utf8.offset(key, i + 1)
    insert(index, key:sub(1, boundary - 1), row)
  end
end

local function refresh(env, now)
  local file = io.open(env.path, "r")
  if not file then return false end
  local expiry, version = (file:read("*l") or ""):match("^(%d+)\t([%w%-]+)$")
  if not expiry or tonumber(expiry) <= now then file:close(); return false end
  if env.version ~= version then
    local exact, prefixes, latin = {}, {}, {}
    for line in file:lines() do
      -- The first field is a Xiaohe spelling. Only the OCR text is portable.
      local word, seen = line:match("^[^\t]*\t([^%c]+)\t(%d+)$")
      if word then
        seen = tonumber(seen)
        local row = {word = word, rank = seen == 0 and math.huge or seen}
        insert(exact, word, row)
        index_prefixes(prefixes, word, row, 1, true)
        if word:match("^[%w%p%s]+$") then
          local spelling = word:lower():gsub("[^a-z0-9]", "")
          index_prefixes(latin, spelling, row, 3)
        end
      end
    end
    env.exact, env.prefixes, env.latin, env.version = exact, prefixes, latin, version
  end
  file:close()
  return true
end

function M.init(env)
  -- Existing Xiaohe installs keep their direct transliteration and learned words.
  local translators = env.engine.schema.config:get_list("engine/translators")
  for i = 0, translators and translators.size - 1 or -1 do
    local translator = translators:get_value_at(i)
    local name = translator and translator.value
    if name == "lua_translator@*screen_words" then
      env.direct = env.engine.schema.schema_id ~= "double_pinyin_flypy" or activity.stock_flypy(env)
    elseif name == "lua_translator@*wanxiang_screen_words" then
      local ok, wanxiang = pcall(require, "wanxiang/wanxiang")
      env.direct = ok and wanxiang.get_input_method_type(env) == "flypy"
    end
    if env.direct then return end
  end
  activity.start_activity(env)
end

function M.fini(env)
  if not env.direct then activity.stop_activity(env) end
end

function M.tags_match(_, env)
  return not env.direct and not env.engine.context:get_option("ascii_mode")
      and activity.enabled(env) and refresh(env, os.time())
end

function M.func(input, env)
  local ctx = env.engine.context
  local now = os.time()

  local buffered, first, exact, completion, promoted = {}, nil, nil, nil, nil
  local function fresh(row)
    return row and row.rank + 300 > now and row.word ~= first.text
  end
  local function already_promoted(candidate)
    return candidate.text == promoted and candidate.start == first.start and candidate._end == first._end
  end
  local function flush()
    if exact then
      promoted = exact.text
      yield(exact)
    elseif completion then
      promoted = completion.word
      yield(Candidate("capy_screen_completion", first.start, first._end, promoted, "屏"))
    end
    for _, candidate in ipairs(buffered) do
      if not already_promoted(candidate) then yield(candidate) end
    end
  end

  -- Keep the native first choice and its commit/learning behavior. Only read
  -- ahead far enough to choose one screen suggestion for the second slot.
  local count = 0
  for candidate in input:iter() do
    count = count + 1
    if count <= 12 then
      if count == 1 then
        first = candidate
        yield(first)
        local raw = ctx.input:sub(first.start + 1, first._end):lower()
        if fresh(env.latin[raw]) then completion = env.latin[raw] end
      else
        buffered[#buffered + 1] = candidate
      end
      if candidate.start == first.start and candidate._end == first._end then
        if not exact and fresh(env.exact[candidate.text]) then exact = candidate end
        local row = env.prefixes[candidate.text]
        if not completion and fresh(row) and
            (utf8.len(candidate.text) >= 2 or (count == 1 and candidate._end - candidate.start >= 2)) then
          completion = row
        end
      end
      if count == 12 then flush() end
    elseif not already_promoted(candidate) then
      yield(candidate)
    end
  end
  if count > 0 and count < 12 then flush() end
end

return M
