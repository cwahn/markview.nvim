-- Run from the checkout with: nvim --headless -u NONE -i NONE -l test/table_layout_spec.lua
-- The only external dependency is the installed markdown + markdown_inline parsers.
vim.opt.runtimepath:prepend(vim.fn.expand("~/.local/share/nvim/site"))
local path = debug.getinfo(1, "S").source:sub(2)
vim.opt.runtimepath:prepend(vim.fn.fnamemodify(path, ":p:h:h"))

local layout = require("markview.renderers.markdown.table_layout")
local single = require("markview.presets").tables.single

local function equal(expected, actual)
	assert(vim.deep_equal(expected, actual),
		("Expected %s, got %s"):format(vim.inspect(expected), vim.inspect(actual)))
end

local function flatten(line)
	local chunks = {}
	for i, run in ipairs(line) do
		chunks[i] = run.text
	end
	return table.concat(chunks)
end

local function table_node(text)
	local function find(node)
		if node:type() == "pipe_table" then
			return node
		end
		for child in node:iter_children() do
			local result = find(child)
			if result then
				return result
			end
		end
	end
	return assert(find(vim.treesitter.get_string_parser(text, "markdown"):parse()[1]:root()))
end

local function grid(rows, width, opts)
	local out = assert(layout.layout(rows, width, vim.tbl_extend("force", { tables = single }, opts or {})))
	local texts = {}
	for i, line in ipairs(out.lines) do
		texts[i] = flatten(line)
		equal(width, vim.fn.strdisplaywidth(texts[i]))
	end
	return texts, out
end

-- Equivalent to OpenTUI's Markdown.test.ts:232–282 (zero horizontal
-- padding in those Markdown tables). Also exercise Markview's padding fallback.
do
	local input = [[| Rank | Issue | Size | Why It Is Ready | Likely Surface |
| --- | --- | --- | --- | --- |
| 1 | A moderately long linked issue title | XS | A longer prose explanation of why the issue is ready. | packages/tui/src/context/sdk.tsx |
| 2 | Another moderately long linked issue title | XS/S | Another longer prose explanation. | packages/core/src/tool/subagent.ts |]]
	local node = table_node(input)
	local _, wide = grid(node, 110, { source = input, padding = 0 })
	equal({ 4, 32, 4, 36, 28 }, wide.widths)
	local _, narrow = grid(node, 20, { source = input, padding = 0 })
	equal({ 1, 4, 1, 4, 4 }, narrow.widths)
	local _, fallback = grid(node, 20, { source = input })
	equal(narrow, fallback)
	local out, reason = layout.layout(node, 10, { source = input })
	equal(nil, out)
	equal("does not fit", reason)
end

-- Full-width surplus and growth ties go left first; short columns saturate.
do
	local _, expanded = grid({ { "abc", "d", "" } }, 18)
	equal({ 6, 4, 4 }, expanded.widths)
	local _, tied = grid({ { "abcd", "abcd", "abcd" } }, 11, { padding = 0 })
	equal({ 3, 2, 2 }, tied.widths)
	local _, saturated = grid({ { "x", "abcdef", "abcdefghij" } }, 17, { padding = 0 })
	equal({ 1, 5, 7 }, saturated.widths)
end

-- Punctuation is retained; overlong URL pieces hard-wrap without losing bytes.
do
	local url = "https://reallylonghost.example/abcdefghijk?q=longvalue"
	local lines = grid({ { { { text = url, hl = "URL" } } } }, 8, { padding = 0 })
	local fragments = {}
	for i = 2, #lines - 1 do
		fragments[#fragments + 1] = lines[i]:match("^│(.-) *│$")
	end
	equal(url, table.concat(fragments))
	equal({ "┌────┐", "│go/ │", "│abcd│", "│efgh│", "│?   │", "└────┘" },
		(grid({ { "go/abcdefgh?" } }, 6, { padding = 0 })))
	equal({ "┌────┐", "│aaaa│", "│bc  │", "└────┘" },
		(grid({ { "aaaa   bc" } }, 6, { padding = 0 })))
end

-- CJK cells keep a two-cell floor even when ordinary columns shrink to one.
do
	local lines, out = grid({ { "漢字語", "ab" } }, 6)
	equal({ 2, 1 }, out.widths)
	equal({ "┌──┬─┐", "│漢│a│", "│字│b│", "│語│ │", "└──┴─┘" }, lines)
	local fail, reason = layout.layout({ { "漢", "a" } }, 5)
	equal(nil, fail)
	equal("does not fit", reason)
end

-- Adjacent styles don't create word breaks or split combining / ZWJ sequences.
do
	local _, styled = grid({ { {
		{ text = "a ", hl = "A" }, { text = "bC", hl = "B" }, { text = "de", hl = "C" },
	} } }, 6, { padding = 0 })
	equal({ text = "bC", hl = "B" }, styled.lines[3][2])
	equal({ text = "de", hl = "C" }, styled.lines[3][3])

	local emoji = "👩‍💻"
	local cells = vim.fn.strdisplaywidth(emoji)
	local lines, out = grid({ { {
		{ text = "e", hl = "Base" }, { text = "́👩", hl = "Accent" },
		{ text = "‍💻é", hl = "Rest" },
	} } }, cells + 2, { padding = 0 })
	local accent = "│é" .. (" "):rep(cells - 1) .. "│"
	equal({ "┌" .. ("─"):rep(cells) .. "┐", accent, "│" .. emoji .. "│", accent,
		"└" .. ("─"):rep(cells) .. "┘" }, lines)
	equal({ text = "e", hl = "Base" }, out.lines[2][2])
	equal({ text = "́", hl = "Accent" }, out.lines[2][3])
	equal({ text = "👩", hl = "Accent" }, out.lines[3][2])
	equal({ text = "‍💻", hl = "Rest" }, out.lines[3][3])
end

-- Alignment applies on every wrapped line; shorter cells stay top-aligned.
do
	local lines, out = grid({ { "L", "a b cd", "R" }, { "one two", "x", "12345" } }, 19, {
		alignments = { "left", "center", "right" },
		tables = { parts = single.parts, hl = { top = { "Corner", "Rule" }, row = { "Edge", "Divider" } } },
	})
	equal({
		"┌─────┬─────┬─────┐",
		"│ L   │ a b │   R │",
		"│     │ cd  │     │",
		"├─────┼─────┼─────┤",
		"│ one │  x  │ 123 │",
		"│ two │     │  45 │",
		"└─────┴─────┴─────┘",
	}, lines)
	equal({ [0] = { 2, 3 }, [1] = { 5, 6 } }, out.row_spans)
	equal({ text = "┌", hl = "Corner" }, out.lines[1][1])
	equal({ text = "─────", hl = "Rule" }, out.lines[1][2])
	equal({ text = "│", hl = "Edge" }, out.lines[5][1])
	equal({ text = "│", hl = "Divider" }, out.lines[5][3])
end

do
	local cell = [=[**strong** *italic* ~~strike~~ ` a\|b ` [label](<https://example> "title") <x@y.test> <https://example> ![alt](img) \|]=]
	equal({
		{ text = "strong", hl = "@markup.strong" }, { text = " " },
		{ text = "italic", hl = "@markup.italic" }, { text = " " },
		{ text = "strike", hl = "@markup.strikethrough" }, { text = " " },
		{ text = "a|b", hl = "MarkviewInlineCode" }, { text = " " },
		{ text = "label", hl = "MarkviewHyperlink" },
		{ text = " (https://example)", hl = "@markup.link.destination" }, { text = " " },
		{ text = "x@y.test", hl = "MarkviewEmail" }, { text = " " },
		{ text = "https://example", hl = "MarkviewEmail" }, { text = " alt |" },
	}, (assert(layout.inline_runs(cell))))
	equal({
		{ text = "label" }, { text = " (x)", hl = "Destination" },
	}, (assert(layout.inline_runs("[label](x)", {
		inline_hl = { inline_link = false, link_destination = "Destination" },
	}))))
end

-- Missing outer pipes, uneven rows, empty middle cell, escaped code pipe,
-- and colon alignment come through the real Tree-sitter parser.
do
	local input = [=[

Left | Center | Right
:--- | :---: | ---:
`x\|y` |  | z
short | q
1 | 2 | 3 | ignored]=]
	local node = table_node(input)
	local lines, out = grid(node, 26, { source = input })
	equal({
		"┌───────┬────────┬───────┐",
		"│ Left  │ Center │ Right │",
		"├───────┼────────┼───────┤",
		"│ x|y   │        │     z │",
		"├───────┼────────┼───────┤",
		"│ short │   q    │       │",
		"├───────┼────────┼───────┤",
		"│ 1     │   2    │     3 │",
		"└───────┴────────┴───────┘",
	}, lines)
	equal({ [1] = { 2, 2 }, [2] = { 3, 3 }, [3] = { 4, 4 }, [4] = { 6, 6 }, [5] = { 8, 8 } },
		out.row_spans)

	local buf = vim.api.nvim_create_buf(false, true)
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(input, "\n", { plain = true }))
	equal(lines, (grid(node, 26, { source = buf })))
	vim.api.nvim_buf_delete(buf, { force = true })
end

for _, input in ipairs({
	"> | h | i |\n> | --- | --- |\n> | a | b |",
	"- | h | i |\n  | --- | --- |\n  | a | b |",
	"> - | h | i |\n>   | --- | --- |\n>   | a | b |",
}) do
	local lines = grid(table_node(input), 9, { source = input })
	equal({ "┌───┬───┐", "│ h │ i │", "├───┼───┤", "│ a │ b │", "└───┴───┘" }, lines)
end

print("table_layout_spec: all assertions passed")
