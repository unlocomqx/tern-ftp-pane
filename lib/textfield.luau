local M = {}

local function is_cont(b: number?): boolean
	return b ~= nil and b >= 0x80 and b < 0xC0
end

local function prev(s: string, i: number): number
	if i <= 0 then
		return 0
	end
	local j = i - 1
	while j > 0 and is_cont(string.byte(s, j + 1)) do
		j -= 1
	end
	return j
end

local function nxt(s: string, i: number): number
	if i >= #s then
		return #s
	end
	local j = i + 1
	while j < #s and is_cont(string.byte(s, j + 1)) do
		j += 1
	end
	return j
end

function M.u16(s: string): number
	local n = 0
	local ok = pcall(function()
		for _, c in utf8.codes(s) do
			n += if c > 0xFFFF then 2 else 1
		end
	end)
	return if ok then n else #s
end

function M.insert(s: string, cur: number, text: string): (string, number)
	return string.sub(s, 1, cur) .. text .. string.sub(s, cur + 1), cur + #text
end

-- Applies an editing key. Returns the new text and cursor, and whether the key was used.
function M.key(s: string, cur: number, key): (string, number, boolean)
	cur = math.clamp(cur, 0, #s)
	local name = key.name
	if name == "paste" then
		local t = string.gsub(key.text or "", "[\r\n]+", "")
		local a, b = M.insert(s, cur, t)
		return a, b, true
	elseif name == "backspace" then
		if key.meta then
			return string.sub(s, cur + 1), 0, true
		end
		local p = prev(s, cur)
		return string.sub(s, 1, p) .. string.sub(s, cur + 1), p, true
	elseif name == "delete" then
		local n = nxt(s, cur)
		return string.sub(s, 1, cur) .. string.sub(s, n + 1), cur, true
	elseif name == "left" then
		return s, if key.meta then 0 else prev(s, cur), true
	elseif name == "right" then
		return s, if key.meta then #s else nxt(s, cur), true
	elseif name == "home" then
		return s, 0, true
	elseif name == "end" then
		return s, #s, true
	end
	local text = key.text
	if text and text ~= "" and not key.ctrl and not key.meta and not string.find(text, "[%c]") then
		local a, b = M.insert(s, cur, text)
		return a, b, true
	end
	return s, cur, false
end

return M
