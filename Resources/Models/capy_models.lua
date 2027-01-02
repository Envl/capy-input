-- Capy Companion Models
-- Connects stock Rime/Squirrel to capy-companion's native Context Reranker
-- and 26-Key Typo & Abbreviation Recovery models over a timeout-bounded local socket.
local M = {}

local US = string.char(31)
local RS = string.char(30)
local CONTEXT_TTL_SEC = 30
local MAX_BUFFER = 8
local PROPOSE_TIMEOUT_MS = 30
local EVAL_TIMEOUT_MS = 80

-- The scorer accepts 32 scalars; the server selects the decoder's shorter window.
local function paragraph_tail(text)
  local start = utf8.offset(text, -32) or 1
  local tail = text:sub(start)
  local first = 1
  for offset, cp in utf8.codes(tail) do
    if cp < 32 or (cp >= 0x7F and cp <= 0x9F) or cp == 0x2028 or cp == 0x2029 then
      first = offset + #utf8.char(cp)
    end
  end
  return tail:sub(first)
end

local function bounded_context(text)
  local ok, tail = pcall(paragraph_tail, text)
  return ok and tail or ""
end

local function sanitize(s)
  if not s then return "" end
  return (s:gsub("[\t\r\n" .. RS .. US .. "]", ""))
end

local function load_ipc()
  local dir = rime_api and rime_api.get_user_data_dir and rime_api.get_user_data_dir()
  if not dir or dir == "" then return nil end
  local path = dir .. "/lua/capy_ipc.so"
  local loader = package and package.loadlib and package.loadlib(path, "luaopen_capy_ipc")
  if not loader then return nil end
  local ok, mod = pcall(loader)
  if ok and type(mod) == "table" and type(mod.request) == "function" then
    return mod
  end
  return nil
end

local other_wanxiang_layout = {}
for _, marker in ipairs({"Ⅴ", "Ⅶ", "Ⅸ", "Ⅹ", "Ⅺ", "Ⅻ"}) do
  other_wanxiang_layout["xform/" .. marker .. "//"] = true
end

-- Modes: 0=Full, 1=Flypy, 2=MSPY, 3=ZRM, 4=ABC, 5=PYJJ, 6=ST.
local function detect_recovery_mode(schema)
  if not schema then return nil end
  local id = (schema.schema_id or ""):lower()
  if id == "double_pinyin_mspy" or id:find("mspy", 1, true) then return 2, true end
  if id:find("flypy", 1, true) then return 1, true end
  if id == "double_pinyin" or id:find("_zrm", 1, true) then return 3, true end
  if id == "double_pinyin_abc" or id:find("_abc", 1, true) then return 4, true end
  if id == "double_pinyin_pyjj" or id:find("pyjj", 1, true) then return 5, true end
  if id == "double_pinyin_st" or id:find("_st", 1, true) then return 6, true end
  if id:find("wubi", 1, true) or id:find("cangjie", 1, true) or id:find("stroke", 1, true)
      or id:find("bopomofo", 1, true) or id:find("terra", 1, true) or id:find("jyutping", 1, true)
      or id:find("double_pinyin", 1, true) then
    return nil
  end

  local cfg = schema.config
  if cfg then
    local algebra = cfg:get_list("speller/algebra")
    if algebra then
      local has_sh_u = false
      local has_iu_q = false
      local other_double = false
      for i = 0, algebra.size - 1 do
        local item = algebra:get_value_at(i)
        local rule = item and item.value or ""
        if rule == "xform/Ⅲ//" then
          return 1, true
        elseif rule == "xform/Ⅳ//" then
          return 2, true
        elseif rule == "xform/Ⅱ//" then
          return 3, true
        elseif rule == "xform/Ⅵ//" then
          return 4, true
        elseif rule == "xform/Ⅷ//" then
          return 5, true
        elseif rule == "xform/Ⅰ//" then
          return 0, true
        elseif other_wanxiang_layout[rule] then
          return nil
        elseif rule:find("^xform/%^sh/U/") or rule:find("^xform/%^sh/Ⓤ/") then
          has_sh_u = true
        elseif rule:find("^xform/iu%$/Q/") or rule:find("xform/iu%(.*%)/Ⓠ") then
          has_iu_q = true
        elseif rule:find("^xform/%^sh/[A-Z]/") then
          other_double = true
        end
      end
      if has_sh_u and has_iu_q then return 1, true end
      if other_double then return nil end
    end
  end
  return 0, id:find("pinyin", 1, true) ~= nil and not id:find("t9", 1, true)
end

local function read_flags(env)
  local file = io.open(env.enabled_path, "r")
  local line = file and file:read("*l")
  if file then file:close() end
  local ctx_flag, rec_flag, focus = (line or ""):match("^([01])\t([01])\t?(.*)$")
  if ctx_flag ~= "1" or env.focus ~= focus then
    env.before_text = ""
    env.before_time = 0
  end
  env.focus = focus
  return ctx_flag == "1", rec_flag == "1"
end

local function split_tabs(line)
  local fields = {}
  local pos = 1
  while true do
    local idx = line:find("\t", pos, true)
    if not idx then
      fields[#fields + 1] = line:sub(pos)
      break
    end
    fields[#fields + 1] = line:sub(pos, idx - 1)
    pos = idx + 1
  end
  return fields
end

local function recent_context(env, now)
  local age = now - env.before_time
  return age >= 0 and age <= CONTEXT_TTL_SEC and env.before_text or ""
end

local function collect_before(env, ctx, seg)
  local base = recent_context(env, os.time())
  local confirmed = {}
  if seg and seg.start > 0 and ctx and ctx.composition then
    local segmentation = ctx.composition:toSegmentation()
    if segmentation then
      for _, prev in ipairs(segmentation:get_segments()) do
        if prev._end <= seg.start then
          local cand = prev:get_selected_candidate()
          if cand and cand.text and cand.text ~= "" then
            confirmed[#confirmed + 1] = cand.text
          end
        end
      end
    end
  end
  if #confirmed > 0 then
    base = bounded_context(base .. table.concat(confirmed))
  end
  for _, cp in utf8.codes(base) do
    if cp >= 0x3400 and cp <= 0x9FFF then return base end
  end
  return ""
end

local function query_previews(env, codes)
  local tr = env.script_translator
  if not tr or #codes == 0 then return nil end
  local groups = {}
  for _, code in ipairs(codes) do
    local probe = Segment(0, #code)
    probe.tags = Set({"abc"})
    local ok, translation = pcall(tr.query, tr, code, probe)
    local titles = { sanitize(code) }
    if ok and translation then
      local seen = {}
      local count = 0
      for cand in translation:iter() do
        if cand._end == #code then
          local title = cand.text
          if env.recovery_simplifier and env.engine.context:get_option("simplification") then
            title = env.recovery_simplifier:convert(title)
          end
          local text = sanitize(title)
          if text ~= "" and not seen[text] then
            seen[text] = true
            count = count + 1
            titles[#titles + 1] = text
            if count >= 3 then break end
          end
        end
      end
    end
    groups[#groups + 1] = table.concat(titles, RS)
  end
  return table.concat(groups, US)
end

local function is_traditional(ctx)
  return ctx:get_option("traditionalization")
      or ctx:get_option("zh_hant")
      or ctx:get_option("zh_hant_tw")
      or ctx:get_option("s2t")
      or ctx:get_option("s2tw")
      or ctx:get_option("s2hk")
end

-- All filter instances in this Lua VM share a handle to the profile-local DB.
-- Only explicit selections of a displayed exact alternative are stored.
local choices_db
local function choices()
  if not choices_db and LevelDb then
    local db = LevelDb("capy_sentence_choices")
    if db and (db:loaded() or db:open()) then choices_db = db end
  end
  return choices_db
end

local function remember_choice(env, ctx, text)
  local menu = env.choice_menu
  env.choice_menu = nil
  if not menu or ctx.input ~= menu.raw or not menu.alternatives[text] then return end
  local seg = ctx.composition:back()
  if not seg or seg.selected_index == 0 or seg.start ~= 0 or seg._end ~= #menu.raw then return end
  local selected = seg:get_selected_candidate()
  if selected and selected.text == text then
    local db = choices()
    if db then db:update(menu.key, text) end
  end
end

function M.init(env)
  local base = (os.getenv("HOME") or "") .. "/Library/Caches/CapyModels"
  env.enabled_path = base .. "/enabled"
  env.socket_path = base .. "/ipc.sock"
  env.ipc = load_ipc()
  env.before_text = ""
  env.before_time = 0
  env.recovery_mode, env.sentence_mode = detect_recovery_mode(env.engine.schema)
  if env.recovery_mode == 2 and Opencc then
    -- Script translator previews precede the stock schema's Simplified Chinese filter.
    local ok, converter = pcall(Opencc, "t2s.json")
    if ok then env.recovery_simplifier = converter end
  end

  if Component and Component.Translator then
    local ok, tr = pcall(Component.Translator, env.engine, "translator", "script_translator")
    if ok and tr then
      pcall(tr.set_memorize_callback, tr, function() return false end)
      env.script_translator = tr
    end
  end

  local ctx = env.engine.context
  env.commit_conn = ctx.commit_notifier:connect(function(context)
    local text = context:get_commit_text() or ""
    remember_choice(env, context, text)
    local previous_focus = env.focus
    if not read_flags(env) or text == "" then return end
    -- Squirrel may commit an old composition while its client is losing focus.
    if previous_focus and previous_focus ~= env.focus then return end
    local now = os.time()
    env.before_text = bounded_context(recent_context(env, now) .. text)
    env.before_time = now
  end)
  env.option_conn = ctx.option_update_notifier:connect(function(context, name)
    if name == "ascii_mode" and context:get_option("ascii_mode") then
      env.before_text = ""
      env.before_time = 0
    end
  end)
end

function M.fini(env)
  -- Squirrel reopens user databases for sync after destroying sessions.
  -- Other filter instances can lazily reopen the shared choice database.
  if choices_db then
    choices_db:close()
    choices_db = nil
  end
  if env.commit_conn then
    env.commit_conn:disconnect()
    env.commit_conn = nil
  end
  if env.option_conn then
    env.option_conn:disconnect()
    env.option_conn = nil
  end
  if env.script_translator then
    env.script_translator = nil
    -- Lua owns the preview translator, which also holds the native user DB.
    collectgarbage("collect")
  end
  if env.ipc and env.ipc.close then
    pcall(env.ipc.close)
  end
end

local function make_candidate_reader(input)
  local iterator, state, control = input:iter()
  local exhausted = false
  return function()
    if exhausted then return nil end
    local cand = iterator(state, control)
    control = cand
    if not cand then exhausted = true end
    return cand
  end
end

local function drain_remaining(next_candidate, yielded)
  while true do
    local cand = next_candidate()
    if not cand then break end
    if not yielded or not yielded[cand.text] then
      yield(cand)
    end
  end
end

local function passthrough(input)
  for cand in input:iter() do
    yield(cand)
  end
end

function M.func(input, env)
  env.choice_menu = nil
  local ctx_on, rec_on = read_flags(env)
  if not ctx_on and not rec_on then
    return passthrough(input)
  end
  if not env.ipc then
    env.ipc = load_ipc()
    if not env.ipc then return passthrough(input) end
  end

  local ctx = env.engine.context
  if not ctx or ctx:get_option("ascii_mode") or is_traditional(ctx) then
    return passthrough(input)
  end
  local comp = ctx.composition
  if not comp or comp:empty() then
    return passthrough(input)
  end
  local seg = comp:back()
  if not seg or not seg:has_tag("abc") then
    return passthrough(input)
  end

  local raw = (ctx.input or ""):sub(seg.start + 1, seg._end)
  -- Explicit syllable boundaries and longer compositions belong to the native translator.
  if env.sentence_mode and (#raw > 64 or raw:find("[' ]")) then
    return passthrough(input)
  end
  local mode = env.recovery_mode
  local microsoft = mode == 2
  local uses_semicolon = mode == 2 or mode == 6
  local extended_eval = mode ~= nil and mode >= 2
  local can_recover = rec_on and mode ~= nil and mode <= 2 and env.script_translator ~= nil
      and #raw >= 3 and #raw <= 64 and raw:match(microsoft and "^[a-z;]+$" or "^[a-z]+$") ~= nil

  local want_sentence = env.sentence_mode and #raw >= 4 and #raw <= 64
      and raw:match(uses_semicolon and "^[a-z;]+$" or "^[a-z]+$") and (mode == 0 or #raw % 2 == 0)
  local before = ctx_on and collect_before(env, ctx, seg) or ""

  -- Buffer only the leading window of candidates; stream the tail lazily.
  local next_candidate = make_candidate_reader(input)
  local buffered = {}
  local native_titles = {}
  for _ = 1, MAX_BUFFER do
    local cand = next_candidate()
    if not cand then break end
    buffered[#buffered + 1] = cand
    native_titles[#native_titles + 1] = sanitize(cand.text)
  end
  if #buffered == 0 then return end

  local full_segment_lead = buffered[1].start == seg.start and buffered[1]._end == seg._end
  local want_context = ctx_on and before ~= "" and full_segment_lead and #buffered >= 2

  -- Round-trip 1: ask native key recovery whether this spelling has shortlisted alternatives.
  local preview_payload = ""
  if can_recover then
    local prop_req = (microsoft and "P2\t" or "P\t") .. tostring(mode) .. "\t" .. raw .. "\n"
    local prop_resp = env.ipc.request(env.socket_path, prop_req, PROPOSE_TIMEOUT_MS)
    if prop_resp and prop_resp:sub(1, 3) == "OK\t" then
      local fields = split_tabs(prop_resp)
      local codes = {}
      for i = 2, #fields do
        if fields[i] ~= "" then codes[#codes + 1] = fields[i] end
      end
      if #codes > 0 then
        preview_payload = query_previews(env, codes) or ""
      end
    end
  end

  if not want_sentence and not want_context and preview_payload == "" then
    for _, cand in ipairs(buffered) do yield(cand) end
    drain_remaining(next_candidate, nil)
    return
  end

  -- Round-trip 2: combined recovery ranking + contextual reranking.
  local spans, ordinary = {}, {}
  if want_sentence then
    for i, cand in ipairs(buffered) do
      ordinary[i] = "0"
      if cand.start == seg.start and cand._end == seg._end then
        local kind = cand:get_genuine().type
        -- A learned Rime phrase still has a pronunciation and can be a fuzzy match.
        local phonetic = kind == "phrase" or kind == "user_phrase" or kind == "sentence"
        spans[i] = phonetic and "1" or "2"
        if (kind == "phrase" or kind == "sentence") and (cand.type == "phrase" or cand.type == "sentence") then
          ordinary[i] = "1"
        end
      else
        spans[i] = "0"
      end
    end
  end
  local eval_before = (want_context or want_sentence) and before or ""
  local eval_req = table.concat({
    extended_eval and "E2" or "E",
    tostring(mode or 0),
    sanitize(raw),
    sanitize(eval_before),
    table.concat(native_titles, US),
    preview_payload,
    table.concat(spans),
    table.concat(ordinary),
  }, "\t") .. "\n"

  local eval_resp = env.ipc.request(env.socket_path, eval_req, EVAL_TIMEOUT_MS)
  if not eval_resp or eval_resp:sub(1, 3) ~= "OK\t" then
    for _, cand in ipairs(buffered) do yield(cand) end
    drain_remaining(next_candidate, nil)
    return
  end

  local fields = split_tabs(eval_resp)
  local promote_native = tonumber(fields[2]) or 0
  local promote_rec_title = fields[3] or ""
  local promote_rec_code = fields[4] or ""
  local extras_raw = fields[5] or ""
  local protected_native = fields[6] or ""
  local exact_sentence = fields[7] or ""

  local extras = {}
  if extras_raw ~= "" then
    for item in extras_raw:gmatch("[^" .. US .. "]+") do
      local title, code = item:match("^([^" .. RS .. "]+)" .. RS .. "(.*)$")
      if title and title ~= "" then
        extras[#extras + 1] = { title = title, code = code or "" }
      end
    end
  end

  if promote_native == 0 and promote_rec_title == "" and #extras == 0 and protected_native == "" and exact_sentence == "" then
    for _, cand in ipairs(buffered) do yield(cand) end
    drain_remaining(next_candidate, nil)
    return
  end

  local yielded = {}
  local function emit_recovery(title, code)
    if title == "" or yielded[title] then return end
    yielded[title] = true
    local cand = Candidate("capy_recovery", seg.start, seg._end, title, "")
    cand.preedit = buffered[1].preedit
    yield(cand)
  end

  local function emit_native(cand)
    if not cand or yielded[cand.text] then return end
    yielded[cand.text] = true
    yield(cand)
  end

  if microsoft and (promote_rec_title ~= "" or #extras > 0) then
    -- The stock speller consumes two keys per syllable. Keep the user's
    -- full-span spellings (including learned words) ahead of speculative edits.
    for _, cand in ipairs(buffered) do
      if cand.start ~= seg.start or cand._end ~= seg._end then break end
      local kind = cand:get_genuine().type
      local full = not cand.text:find("[%z\1-\127]") and utf8.len(cand.text) * 2 == #raw
      if not full and kind ~= "user_phrase" and kind ~= "custom_phrase" then break end
      emit_native(cand)
    end
  end

  local exact = {}
  for index in protected_native:gmatch("%d+") do
    local cand = buffered[tonumber(index)]
    if cand then exact[#exact + 1] = cand end
  end
  if exact_sentence ~= "" then
    local native
    for i, cand in ipairs(buffered) do
      if spans[i] ~= "0" and cand.text == exact_sentence then native = cand; break end
    end
    if native then
      exact[#exact + 1] = native
    else
      local cand = Candidate("capy_sentence", seg.start, seg._end, exact_sentence, "")
      cand.preedit = full_segment_lead and buffered[1].preedit or raw
      exact[#exact + 1] = cand
    end
  end

  -- Prefer the user's last explicit choice when it is available for these exact keys.
  if #exact >= 2 and seg.start == 0 and seg._end == #ctx.input then
    local key = env.engine.schema.schema_id .. ":" .. mode .. ":" .. raw
    local db = choices()
    local preferred = db and db:fetch(key)
    local menu = {key = key, raw = raw, alternatives = {}}
    local leader = exact[1]
    for _, cand in ipairs(exact) do
      if cand.text == preferred then leader = cand; break end
    end
    for _, cand in ipairs(exact) do
      if cand.text ~= leader.text then menu.alternatives[cand.text] = true end
    end
    env.choice_menu = menu
    emit_native(leader)
  end
  for _, cand in ipairs(exact) do emit_native(cand) end

  -- 1. Promoted recovery candidate (when key recovery wins Stage-3 gate).
  if promote_rec_title ~= "" then
    emit_recovery(promote_rec_title, promote_rec_code)
  end

  -- 2. Context-reranked native winner (when context teacher promotes a same-length candidate).
  if promote_native >= 2 and promote_native <= #buffered then
    local winner = buffered[promote_native]
    if winner.start == seg.start and winner._end == seg._end then
      emit_native(winner)
    end
  end

  -- 3. Native leader (if not already emitted).
  emit_native(buffered[1])

  -- 4. Extra recovery candidates right behind the leader.
  for _, offer in ipairs(extras) do
    emit_recovery(offer.title, offer.code)
  end

  -- 5. Remaining buffered native candidates, then stream the rest untouched.
  for i = 2, #buffered do
    emit_native(buffered[i])
  end
  drain_remaining(next_candidate, yielded)
end

return M
