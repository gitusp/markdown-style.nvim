-- Wraps the text of a diagram's label at a width, between words where it can (design.md
-- フローチャートと状態遷移図).
local M = {}

local CHAR = "[%z\1-\127\194-\244][\128-\191]*"

-- Characters that do not start a line, and ones that do not end one, as Japanese line breaking
-- rules have it. Of the first, the closing marks end a word, and the long vowel mark and the small
-- kana do not.
local NO_START, NO_END, CLOSE = {}, {}, {}
for ch in ("、。，．・：；？！）」』】〕〉》］｝…,.:;?!)]}"):gmatch(CHAR) do
	NO_START[ch], CLOSE[ch] = true, true
end
for ch in ("ーぁぃぅぇぉっゃゅょゎァィゥェォッャュョヮ"):gmatch(CHAR) do
	NO_START[ch] = true
end
for ch in ("（「『【〔〈《［｛([{"):gmatch(CHAR) do
	NO_END[ch] = true
end

-- Japanese text puts no space between words. A word most often ends in one of these kana, a
-- particle or the end of a verb or an adjective, where kanji or katakana follow, where kanji give
-- way to katakana, and where katakana give way to any other wide character.
local WORD_END = {}
for ch in ("はがをにでとのへもやからばてたるいなずど"):gmatch(CHAR) do
	WORD_END[ch] = true
end

---@alias markdown_style.wrap.Char {[1]: string, [2]: integer} A character and the cells it takes.

-- "kanji", "katakana", or nil for another character.
---@param c markdown_style.wrap.Char
local function script(c)
	local b1, b2, b3 = c[1]:byte(1, 3)
	local cp = b3 and (b1 - 224) * 4096 + (b2 - 128) * 64 + (b3 - 128) or 0
	return cp >= 0x30A0 and cp <= 0x30FF and "katakana" or cp >= 0x3400 and cp <= 0x9FFF and "kanji" or nil
end

-- How a line may break before the j-th character: 0 between two words, 1 inside a word of
-- Japanese text, nil not at all. A space, a - or a /, a closing mark, and a change from or to a
-- narrow character end a word.
---@param cs markdown_style.wrap.Char[]
---@return integer?
local function cut(cs, j)
	local a, b = cs[j - 1], cs[j]
	if b[1] == " " then
		return 0
	elseif NO_START[b[1]] or NO_END[a[1]] then
		return nil
	elseif a[1] == "-" or a[1] == "/" or (a[2] > 1) ~= (b[2] > 1) then
		return 0
	elseif a[2] < 2 then
		return nil
	end
	local sa, sb = script(a), script(b)
	if sa == "katakana" and sb ~= sa then
		return 0
	end
	return (CLOSE[a[1]] or NO_END[b[1]] or sb and (WORD_END[a[1]] or sa and sa ~= sb)) and 0 or 1
end

-- Whether the wrap p ranks before the wrap q, by the measures that M.wrap names, in order.
local function before(p, q)
	for k = 1, 4 do
		if p[k] ~= q[k] then
			return p[k] < q[k]
		end
	end
	return false
end

-- The characters that nvim draws for a line of text. A line drawn after another cell must take the
-- cells it takes on its own, so a first character that joins the cell before it, as a combining
-- mark or U+200D does, joins a space instead.
---@param line string
---@return string[]
function M.characters(line)
	local cs = vim.fn.split(" " .. line, [[\zs]])
	if cs[1] == " " then
		table.remove(cs, 1)
	end
	return cs
end

---@param line string
---@param out string[]
local function lines(line, width, out)
	local cs = {}
	for _, ch in ipairs(M.characters(line)) do
		cs[#cs + 1] = { ch, vim.api.nvim_strwidth(ch) }
	end
	local n = #cs
	-- start[j] is where a line starts after a break before j, past the spaces.
	local start = { [n + 1] = n + 1 }
	for j = n, 1, -1 do
		start[j] = cs[j][1] == " " and start[j + 1] or j
	end
	-- best[i] wraps the text from i: the breaks inside words wider than width, the lines, the
	-- breaks inside Japanese words, the widest line, and the last character of the first line.
	local best = { [n + 1] = { 0, 0, 0, 0 } }
	for i = n, 1, -1 do
		local w, shown = 0, 0
		for j = i, cs[i][1] ~= " " and n or 0 do
			w = w + cs[j][2]
			shown = cs[j][1] == " " and shown or w
			if shown > width and j > i then
				break
			end
			local kind = j == n and 0 or cut(cs, j + 1)
			local rest = best[start[j + 1]]
			local c = { rest[1] + (kind and 0 or 1), rest[2] + 1, rest[3] + (kind or 0), math.max(rest[4], shown), j }
			if not best[i] or not before(best[i], c) then
				best[i] = c
			end
		end
	end
	local i, first = start[1], #out
	while i <= n do
		local s = {}
		for j = i, best[i][5] do
			s[#s + 1] = cs[j][1]
		end
		out[#out + 1], i = (table.concat(s):gsub(" +$", "")), start[best[i][5] + 1]
	end
	if #out == first then
		out[#out + 1] = ""
	end
end

-- The lines of text, each line of it wrapped at width cells. A word breaks inside only when it is
-- wider than width. Then come the fewest lines, the fewest breaks inside a word of Japanese text,
-- the narrowest widest line, and the fullest first lines.
---@param text string Lines joined by "\n".
---@param width integer
---@return string[]
function M.wrap(text, width)
	local out = {}
	for _, line in ipairs(vim.split(text, "\n", { plain = true })) do
		lines(line, width, out)
	end
	return out
end

return M
