-- Run from Companion with: lua Tests/sentence-selection.lua
local filter = dofile("Resources/Models/capy_models.lua")
local codes = "zvxbvevhtuhcbh"
local target = "最新这张图好棒"
local wrong = "最新这张图好办"
local homophone = "醉心这张图好棒"
local flags = os.tmpname()
local file = assert(io.open(flags, "w"))
file:write("1\t0\n")
file:close()

local saved = {}
LevelDb = function()
  return {
    loaded = function() return true end,
    fetch = function(_, key) return saved[key] end,
    update = function(_, key, value) saved[key] = value end,
  }
end
Candidate = function(kind, start, finish, text)
  return {type = kind, start = start, _end = finish, text = text, get_genuine = function(self) return self end}
end

local function session(schema_id)
  local segment = {start = 0, _end = #codes, has_tag = function() return true end}
  function segment:get_selected_candidate() return self.selected end
  local commit
  local ctx = {
    input = codes,
    composition = {empty = function() return false end, back = function() return segment end},
    get_option = function() return false end,
    get_commit_text = function() return segment.selected.text end,
    commit_notifier = {connect = function(_, callback) commit = callback end},
    option_update_notifier = {connect = function() end},
  }
  local env = {engine = {schema = {schema_id = schema_id}, context = ctx}}
  filter.init(env)
  env.enabled_path = flags
  local function render(title, protected)
    local list = {Candidate("user_phrase", 0, #codes, title), Candidate("phrase", 0, 4, "最新")}
    env.ipc = {request = function(_, request)
      -- The real decoder receives a phonetic full-span candidate and a partial.
      assert(request:match("\t10\n$"))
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
  return render, select
end

local render, select = session("double_pinyin_flypy")
assert(render(wrong, "")[1].text == target)
local menu = render(homophone, "1")
assert(menu[1].text == homophone and menu[2].type == "capy_sentence")
assert(next(saved) == nil)
select(menu, 2)
-- Reopen the filter, then explicitly switch the preference back to the native phrase.
render, select = session("double_pinyin_flypy")
menu = render(homophone, "1")
assert(menu[1].text == target and menu[2].type == "user_phrase")
assert(session("wanxiang_flypy")(homophone, "1")[1].text == homophone)
select(menu, 2)
assert(render(homophone, "1")[1].text == homophone)
os.remove(flags)
print("Mac sentence selection checks passed")
