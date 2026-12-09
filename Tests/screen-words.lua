-- Run with lua5.4 Tests/screen-words.lua from Companion.
package.path = "Resources/ScreenWords/?.lua;" .. package.path
local filter = require("capy_screen_filter")
local snapshot, enabled = os.tmpname(), os.tmpname()
local env = {
  path = snapshot, enabled = enabled,
  engine = {context = {input = "bzj;", get_option = function() return false end}},
}

local function write(rows, lease)
  local file = assert(io.open(snapshot, "w"))
  file:write(os.time() + lease, "\t", lease, "\n", rows)
  file:close()
end

function Candidate(kind, start, finish, text)
  return {type = kind, start = start, _end = finish, text = text}
end

local function menu(words)
  local native, result = {}, {}
  for _, word in ipairs(words) do native[#native + 1] = Candidate("native", 0, 4, word) end
  function yield(candidate) result[#result + 1] = candidate end
  filter.func({iter = function()
    local index = 0
    return function() index = index + 1; return native[index] end
  end}, env)
  return result, native
end

local function test()
  write("ignored\t北京\t0\n\t北京星河\t0\n", 60)
  assert(filter.tags_match(nil, env))
  local result, native = menu({"北京", "背景", "备件"})
  assert(result[1] == native[1] and result[2].text == "北京星河" and result[3] == native[2])

  write("\t北京星河\t0\n\t北境\t0\n", 61)
  assert(filter.tags_match(nil, env))
  result, native = menu({"北京", "背景", "北境", "备件"})
  assert(#result == 4 and result[1] == native[1] and result[2] == native[3] and result[3] == native[2])

  write("\t北京星河\t0\n", -1)
  assert(not filter.tags_match(nil, env))
  write("\t北京星河\t0\n", 62)
  env.direct = true
  assert(not filter.tags_match(nil, env))
  env.direct = false
  os.remove(enabled)
  assert(not filter.tags_match(nil, env))
end

local ok, err = pcall(test)
os.remove(snapshot)
os.remove(enabled)
assert(ok, err)
