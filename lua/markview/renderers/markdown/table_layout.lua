-- Column allocation and word wrapping adapted from OpenTUI v0.9.13:
-- https://github.com/anomalyco/opentui/tree/81983f305f5300dbd906ccdb05cd4161128acfbe
-- Copyright (c) 2025 opentui
--
-- Permission is hereby granted, free of charge, to any person obtaining a copy
-- of this software and associated documentation files (the "Software"), to deal
-- in the Software without restriction, including without limitation the rights
-- to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
-- copies of the Software, and to permit persons to whom the Software is
-- furnished to do so, subject to the following conditions:
--
-- The above copyright notice and this permission notice shall be included in all
-- copies or substantial portions of the Software.
--
-- THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
-- IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
-- FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
-- AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
-- LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
-- OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
-- SOFTWARE.

local M = {}
local display_width = vim.fn.strdisplaywidth
local node_text = vim.treesitter.get_node_text
local default_tables = require("markview.config.markdown").tables

local inline_hl = {
	strong_emphasis = "@markup.strong",
	emphasis = "@markup.italic",
	strikethrough = "@markup.strikethrough",
	code_span = "MarkviewInlineCode",
	inline_link = "MarkviewHyperlink",
	link_destination = "@markup.link.destination",
	autolink = "MarkviewEmail",
}

local function append(runs, text, hl)
	if text == "" then
		return
	end
	local prev = runs[#runs]
	if prev and prev.hl == hl then
		prev.text = prev.text .. text
	else
		runs[#runs + 1] = { text = text, hl = hl }
	end
end

-- Tabs and line breaks in a cell are rendered as spaces: their display width
-- must not depend on the column at which the grid is eventually presented.
local function single_line(text)
	return (text:gsub("[\t\r\n]", " "))
end

local function unescape_pipe(text)
	return (text:gsub("\\|", "|"))
end

local function named_child(node, kind)
	for child in node:iter_children() do
		if child:type() == kind then
			return child
		end
	end
end

--- Convert Markdown cell text or a pipe_table_cell TSNode into styled runs.
--- opts.source is the string or buffer backing a TSNode. opts.inline_hl
--- overrides the groups above by key; false disables that highlight.
function M.inline_runs(cell, opts)
	opts = opts or {}
	if type(cell) ~= "string" and opts.source == nil then
		return nil, "cell node requires opts.source"
	end
	local source = type(cell) == "string" and cell or node_text(cell, opts.source)
	source = vim.trim(single_line(source))
	if source == "" then
		return {}
	end

	local ok, parser = pcall(vim.treesitter.get_string_parser, source, "markdown_inline")
	if not ok then
		return nil, "markdown_inline parser unavailable"
	end
	local root = parser:parse()[1]:root()
	local runs = {}

	local function highlight(kind)
		local override = opts.inline_hl and opts.inline_hl[kind]
		if override == false then
			return nil
		end
		return override or inline_hl[kind]
	end

	local visit
	-- Tree-sitter omits ordinary text between named nodes; keep those gaps.
	local function content(node, hl, strip_delimiters)
		local _, pos = node:start()
		for child in node:iter_children() do
			if child:named() then
				local _, first = child:start()
				append(runs, source:sub(pos + 1, first), hl)
				if not (strip_delimiters and child:type() == "emphasis_delimiter") then
					visit(child, hl)
				end
				_, pos = child:end_()
			end
		end
		local _, last = node:end_()
		append(runs, source:sub(pos + 1, last), hl)
	end

	function visit(node, hl)
		local kind = node:type()
		if kind == "emphasis" or kind == "strong_emphasis" or kind == "strikethrough" then
			content(node, highlight(kind), true)
		elseif kind == "code_span" then
			local text = node_text(node, source)
			local fence = text:match("^`+")
			local body = unescape_pipe(text:sub(#fence + 1, -#fence - 1))
			-- CommonMark removes one surrounding space unless the body is all spaces.
			if body:sub(1, 1) == " " and body:sub(-1) == " " and body:find("[^ ]") then
				body = body:sub(2, -2)
			end
			append(runs, body, highlight(kind))
		elseif kind == "inline_link" then
			local label = named_child(node, "link_text")
			local destination = named_child(node, "link_destination")
			if label then
				content(label, highlight(kind))
			end
			local url = destination and node_text(destination, source) or ""
			url = url:match("^<(.*)>$") or url
			append(runs, " (" .. unescape_pipe(url) .. ")", highlight("link_destination"))
		elseif kind == "email_autolink" or kind == "uri_autolink" then
			append(runs, unescape_pipe(node_text(node, source):sub(2, -2)), highlight("autolink"))
		elseif kind == "image" then
			local alt = named_child(node, "image_description")
			if alt then
				content(alt, hl)
			end
		elseif kind == "backslash_escape" then
			append(runs, node_text(node, source):sub(2), hl)
		else
			append(runs, unescape_pipe(node_text(node, source)), hl)
		end
	end

	content(root, nil)
	return runs
end

local function extract(node, source)
	if not node or node:type() ~= "pipe_table" then
		return nil, "expected a pipe_table node"
	end
	local parent = node:parent()
	while parent do
		local kind = parent:type()
		if kind == "block_quote" or kind == "list_item" or kind == "list" then
			return nil, "nested table"
		end
		parent = parent:parent()
	end
	if source == nil then
		return nil, "table node requires opts.source"
	end

	local rows, source_rows, alignments, delimiter = {}, {}, {}, nil
	for child in node:iter_children() do
		local kind = child:type()
		if kind == "pipe_table_header" or kind == "pipe_table_row" then
			local cells = {}
			for cell in child:iter_children() do
				if cell:type() == "pipe_table_cell" then
					cells[#cells + 1] = cell
				end
			end
			rows[#rows + 1] = cells
			source_rows[#rows] = child:start()
		elseif kind == "pipe_table_delimiter_row" then
			delimiter = child:start()
			for cell in child:iter_children() do
				if cell:type() == "pipe_table_delimiter_cell" then
					local left = named_child(cell, "pipe_table_align_left")
					local right = named_child(cell, "pipe_table_align_right")
					alignments[#alignments + 1] = right and (left and "center" or "right") or "left"
				end
			end
		end
	end
	return rows, source_rows, alignments, delimiter
end

local function crossed_join(prev, char)
	-- Newer Neovim versions return whole graphemes from split(). On older
	-- versions, also keep common emoji sequences intact across codepoints.
	local cp = vim.fn.char2nr(char)
	return prev:sub(-3) == "‍" or cp == 0x200d
		or (cp >= 0xfe00 and cp <= 0xfe0f)
		or (cp >= 0x1f3fb and cp <= 0x1f3ff)
		or (cp >= 0x1f1e6 and cp <= 0x1f1ff and #prev == 4
			and vim.fn.char2nr(prev) >= 0x1f1e6 and vim.fn.char2nr(prev) <= 0x1f1ff)
end

local function measure(runs)
	local normalized, chunks = {}, {}
	for _, run in ipairs(runs) do
		local text = single_line(run.text)
		if text ~= "" then
			normalized[#normalized + 1] = { text = text, hl = run.hl }
			chunks[#chunks + 1] = text
		end
	end
	local chars = {}
	for _, char in ipairs(vim.fn.split(table.concat(chunks), [[\zs]])) do
		local prev = chars[#chars]
		if prev and #char > 1 and crossed_join(prev, char) then
			chars[#chars] = prev .. char
		else
			chars[#chars + 1] = char
		end
	end

	local atoms, natural, minimum = {}, 0, 1
	local index, offset = 1, 1
	for i, char in ipairs(chars) do
		local width, fragments, remaining = display_width(char), {}, #char
		-- Segment concatenated text once so neither style changes nor wraps
		-- split an emoji/combining sequence, but keep its original run styles.
		while remaining > 0 do
			local run = normalized[index]
			local used = math.min(#run.text - offset + 1, remaining)
			append(fragments, run.text:sub(offset, offset + used - 1), run.hl)
			remaining, offset = remaining - used, offset + used
			if offset > #run.text then
				index, offset = index + 1, 1
			end
		end
		atoms[i] = { text = char, width = width, runs = fragments }
		-- Unlike OpenTUI's one-cell floor, reserve enough room for the
		-- widest indivisible unit (normally two cells for CJK/emoji).
		natural, minimum = natural + width, math.max(minimum, width)
	end
	return atoms, math.max(1, natural), minimum
end

local function allocate(naturals, floors, available, padding)
	local count = #naturals
	local budget = available - (count + 1)
	local min_text, natural_text = 0, 0
	for i, natural in ipairs(naturals) do
		min_text, natural_text = min_text + floors[i], natural_text + natural
	end
	if min_text + count * 2 * padding > budget then
		padding = 0
	end
	if min_text > budget then
		return nil
	end
	local pad = 2 * padding
	local widths = {}
	local surplus = budget - (natural_text + count * pad)
	if surplus >= 0 then
		local shared, remainder = math.floor(surplus / count), surplus % count
		for i, natural in ipairs(naturals) do
			widths[i] = natural + pad + shared + (i <= remainder and 1 or 0)
		end
	else
		local growth, capacities = {}, {}
		for i, natural in ipairs(naturals) do
			growth[i], capacities[i] = 0, natural - floors[i]
		end
		-- Compare (growth + 1)^2 / capacity by cross-multiplication;
		-- a strict comparison keeps the leftmost column on ties.
		for _ = 1, budget - min_text - count * pad do
			local best
			for i, capacity in ipairs(capacities) do
				if growth[i] < capacity and (not best
					or (growth[i] + 1)^2 * capacities[best] < (growth[best] + 1)^2 * capacity)
				then
					best = i
				end
			end
			growth[best] = growth[best] + 1
		end
		for i, floor in ipairs(floors) do
			widths[i] = floor + growth[i] + pad
		end
	end
	return widths, padding
end

-- Break at ASCII spaces (tabs have been normalized) and after hyphens,
-- slashes/backslashes, . , ; : ! ? and brackets ()[]{}. Keep punctuation.
-- No Unicode word classes: oversized pieces, including CJK, break at atoms.
local function wrap(atoms, limit)
	local lines, line, width = {}, {}, 0
	local function finish()
		lines[#lines + 1] = { runs = line, width = width }
		line, width = {}, 0
	end
	local function put(atom)
		for _, run in ipairs(atom.runs) do
			append(line, run.text, run.hl)
		end
		width = width + atom.width
	end

	local first, piece_width = 1, 0
	local function place_piece(last)
		if last < first then
			return
		end
		if width > 0 and width + piece_width > limit then
			finish()
		end
		for i = first, last do
			local atom = atoms[i]
			if width + atom.width > limit then
				finish()
			end
			put(atom)
		end
		first, piece_width = last + 1, 0
	end

	for i, atom in ipairs(atoms) do
		if atom.text == " " then
			place_piece(i - 1)
			if width + atom.width > limit then
				finish()
			elseif width > 0 or #lines == 0 then
				put(atom)
			end
			first = i + 1
		else
			piece_width = piece_width + atom.width
			if atom.text:find("^[%-%/\\.,;:!?()%[%]{}]$") then
				place_piece(i)
			end
		end
	end
	place_piece(#atoms)
	if #line > 0 or #lines == 0 then
		finish()
	end
	return lines
end

--- Lay out a pipe_table TSNode (opts.source = buffer or backing string) or a
--- dense list of rows with header first. Row cells may be run lists ({text, hl}
--- pairs) or Markdown strings. The header determines the column count.
--- opts.tables accepts Markview's tables.parts / tables.hl; opts.padding is
--- per side (default 1); opts.alignments supplies "left"/"center"/"right" for
--- explicit rows, and opts.inline_hl is forwarded to inline_runs.
--- Result widths include padding but not borders. Source row keys are 0-based
--- (also for explicit rows); spans are 1-based inclusive content lines. For
--- a TSNode the delimiter source row maps to the rule after the header.
function M.layout(table_node_or_rows, available_width, opts)
	opts = opts or {}
	if type(available_width) ~= "number" or available_width ~= available_width
		or available_width < 1 or available_width == math.huge
	then
		return nil, "does not fit"
	end
	available_width = math.floor(available_width)
	local rows, source_rows, alignments, delimiter = table_node_or_rows, {}, opts.alignments or {}, nil
	if type(table_node_or_rows) ~= "table" then
		rows, source_rows, alignments, delimiter = extract(table_node_or_rows, opts.source)
		if not rows then
			return nil, source_rows
		end
	end
	local count = rows[1] and #rows[1] or 0
	if count == 0 then
		return nil, "empty table"
	end

	local tables = opts.tables or {}
	local parts, hls = {}, {}
	for _, kind in ipairs({ "top", "header", "separator", "row", "bottom" }) do
		parts[kind], hls[kind] = {}, {}
		for i, default in ipairs(default_tables.parts[kind]) do
			local glyph = tables.parts and tables.parts[kind] and tables.parts[kind][i] or default
			-- The allocator reserves one display cell per border/divider.
			if type(glyph) ~= "string" or glyph:find("[\t\r\n]") or display_width(glyph) ~= 1 then
				return nil, "table parts must occupy one display cell each"
			end
			parts[kind][i] = glyph
			local custom = tables.hl and tables.hl[kind]
			if custom and custom[i] ~= nil then
				hls[kind][i] = custom[i] or nil
			else
				hls[kind][i] = default_tables.hl[kind][i]
			end
		end
	end

	local measured, naturals, floors = {}, {}, {}
	for r, row in ipairs(rows) do
		measured[r] = {}
		for c = 1, count do
			local runs, reason = row[c]
			if runs and type(runs) ~= "table" then
				runs, reason = M.inline_runs(runs, opts)
				if not runs then
					return nil, reason
				end
			end
			local atoms, natural, minimum = measure(runs or {})
			measured[r][c] = atoms
			naturals[c] = math.max(naturals[c] or 1, natural)
			floors[c] = math.max(floors[c] or 1, minimum)
		end
	end

	local padding = math.max(0, math.floor(opts.padding or 1))
	local widths
	widths, padding = allocate(naturals, floors, available_width, padding)
	if not widths then
		return nil, "does not fit"
	end

	local function border(line, kind, index, times)
		line[#line + 1] = { text = parts[kind][index]:rep(times or 1), hl = hls[kind][index] }
	end
	local lines, row_spans = {}, {}
	local function rule(kind)
		local line = {}
		border(line, kind, 1)
		for c, width in ipairs(widths) do
			border(line, kind, 2, width)
			border(line, kind, c < count and 4 or 3)
		end
		lines[#lines + 1] = line
	end

	rule("top")
	for r, row in ipairs(measured) do
		local wrapped, height = {}, 1
		for c, width in ipairs(widths) do
			wrapped[c] = wrap(row[c], width - 2 * padding)
			height = math.max(height, #wrapped[c])
		end
		local first_line, kind = #lines + 1, r == 1 and "header" or "row"
		for i = 1, height do
			local line = {}
			border(line, kind, 1)
			for c, width in ipairs(widths) do
				local cell = wrapped[c][i]
				local extra = width - 2 * padding - (cell and cell.width or 0)
				local align = alignments[c]
				local left = align == "right" and extra or align == "center" and math.floor(extra / 2) or 0
				local right = extra - left
				append(line, (" "):rep(padding + left))
				if cell then
					for _, run in ipairs(cell.runs) do
						append(line, run.text, run.hl)
					end
				end
				append(line, (" "):rep(padding + right))
				border(line, kind, c < count and 2 or 3)
			end
			lines[#lines + 1] = line
		end
		row_spans[source_rows[r] or r - 1] = { first_line, #lines }
		rule(r < #measured and "separator" or "bottom")
		if r == 1 and delimiter then
			row_spans[delimiter] = { #lines, #lines }
		end
	end

	-- A standalone combining mark or a custom border glyph can compose
	-- across a boundary. Fall back rather than return a misaligned grid.
	for _, line in ipairs(lines) do
		local chunks = {}
		for i, run in ipairs(line) do
			chunks[i] = run.text
		end
		if display_width(table.concat(chunks)) ~= available_width then
			return nil, "grid text does not compose at the allocated width"
		end
	end
	return { lines = lines, row_spans = row_spans, widths = widths }
end

return M
