-- Run from Companion with: lua Tests/sentence-selection.lua
local filter = dofile("Resources/Models/capy_models.lua")
local codes = "zvxbvevhtuhcbh"
local target = "最新这张图好棒"
local wrong = "最新这张图好办"
local homophone = "醉心这张图好棒"
local flags = os.tmpname()
local function write_flags(line)
  local file = assert(io.open(flags, "w"))
  file:write(line .. "\n")
  file:close()
end
write_flags("1\t0\tfield1")

local saved, db_open = {}, false
LevelDb = function()
  return {
    loaded = function() return db_open end,
    open = function() db_open = true; return true end,
    close = function() db_open = false end,
    fetch = function(_, key) assert(db_open); return saved[key] end,
    update = function(_, key, value) saved[key] = value end,
  }
end
Candidate = function(kind, start, finish, text)
  return {type = kind, start = start, _end = finish, text = text, get_genuine = function(self) return self end}
end

local function session(schema_id)
  local segment = {start = 0, _end = #codes, has_tag = function() return true end}
  function segment:get_selected_candidate() return self.selected end
  local commit, option_update, before
  local ascii = false
  local ctx = {
    input = codes,
    composition = {empty = function() return false end, back = function() return segment end},
    get_option = function(_, name) return name == "ascii_mode" and ascii end,
    get_commit_text = function() return segment.selected.text end,
    commit_notifier = {connect = function(_, callback) commit = callback end},
    option_update_notifier = {connect = function(_, callback) option_update = callback end},
  }
  local env = {engine = {schema = {schema_id = schema_id}, context = ctx}}
  filter.init(env)
  env.enabled_path = flags
  local function render(title, protected)
    local list = {Candidate("user_phrase", 0, #codes, title), Candidate("phrase", 0, 4, "最新")}
    env.ipc = {request = function(_, request)
      before = request:match("^E\t[01]\t[^\t]+\t([^\t]*)\t")
      -- The real decoder receives a phonetic full-span candidate and a partial.
      assert(request:match("\t10\t00\n$"))
      return "OK\t0\t\t\t\t" .. protected .. "\t" .. target
    end}
    local result = {}
    yield = function(cand) result[#result + 1] = cand end
    filter.func({iter = function()
      local i = 0
      return function() i = i + 1; return list[i] end
    end}, env)
    return result
  end
  local function select(candidates, rank)
    segment.selected_index = rank - 1
    segment.selected = candidates[rank]
    commit(ctx)
  end
  local function prefix()
    render(wrong, "")
    return before
  end
  local function set_ascii(value)
    ascii = value
    option_update(ctx, "ascii_mode")
  end
  return render, select, prefix, set_ascii, function() filter.fini(env) end
end

local render, select, _, _, close = session("double_pinyin_flypy")
assert(render(wrong, "")[1].text == target)
local menu = render(homophone, "1")
assert(menu[1].text == homophone and menu[2].type == "capy_sentence")
assert(next(saved) == nil)
select(menu, 2)
-- Reopen the filter, then explicitly switch the preference back to the native phrase.
render, select = session("double_pinyin_flypy")
close()
assert(not db_open)
menu = render(homophone, "1")
assert(db_open)
assert(menu[1].text == target and menu[2].type == "user_phrase")
assert(session("wanxiang_flypy")(homophone, "1")[1].text == homophone)
select(menu, 2)
assert(render(homophone, "1")[1].text == homophone)
local _, commit, before, set_ascii = session("double_pinyin_flypy")
local function type_text(text) commit({{text = text}}, 1) end
assert(before() == "")
type_text("abc，")
assert(before() == "")
type_text("中文")
assert(before() == "abc，中文")
set_ascii(true)
set_ascii(false)
assert(before() == "")
type_text("昨天，")
type_text("在路上。")
assert(before() == "昨天，在路上。")
local _, _, other_before = session("double_pinyin_flypy")
assert(other_before() == "")
type_text("前文\t新段落。")
assert(before() == "新段落。")
type_text(string.rep("前", 50) .. "，")
assert(before() == string.rep("前", 31) .. "，")
write_flags("1\t0\tfield2")
type_text("失焦时提交")
assert(before() == "")
type_text("当前输入")
assert(before() == "当前输入")
local clock = os.time
os.time = function() return clock() + 31 end
assert(before() == "")
os.time = clock
write_flags("0\t1\tfield2")
type_text("未开启")
write_flags("1\t0\tfield2")
assert(before() == "")
os.remove(flags)
print("Mac sentence selection checks passed")
