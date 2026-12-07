-- Run from the checkout: nvim --headless -u NONE -i NONE -l test/table_wrap_spec.lua
local api = vim.api
vim.opt.runtimepath:prepend(vim.fn.expand("~/.local/share/nvim/site"))
vim.opt.runtimepath:prepend(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h"))
vim.cmd.runtime("plugin/markview.lua")

local actions = require("markview.actions")
local markview = require("markview")
local table_wrap = require("markview.renderers.markdown.table_wrap")
local row_calls = {}

local function setup(wrap)
	markview.setup({
		markdown = {
			tables = vim.tbl_extend("force", require("markview.presets").tables.single, { wrap = wrap }),
			list_items = { indent_size = 2, shift_width = 2, marker_minus = { text = "-" } },
			block_quotes = require("markview.presets").block_quotes.obsidian,
		},
		renderers = {
			inline_link_hyperlink = function(ns, buf, item)
				local row, col = item.range.row_start, item.range.col_start
				row_calls[row] = true
				api.nvim_buf_set_extmark(buf, ns, row, col, { virt_text = { { "CUSTOM" } }, virt_text_pos = "inline" })
			end,
		},
	})
end

local buf = api.nvim_get_current_buf()
api.nvim_buf_set_lines(buf, 0, -1, true, {
	"[outside](https://example.org)",
	"",
	"| Head | Other |",
	"| --- | --- |",
	"| [inside](https://example.org/a) | some text |",
	"",
	"| Second | Other |",
	"| --- | --- |",
	"| [other](https://example.org/b) | some text |",
	"",
	"> | Nested |",
	"> | --- |",
	"> | [nested](https://example.org/c) |",
})
vim.bo.filetype = "markdown"
vim.wo.wrap = true
vim.wo.conceallevel = 3
vim.wo.concealcursor = "nc"

local function marks(ns)
	return api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })
end

local function snapshot()
	local result = {}
	for name, ns in pairs(api.nvim_get_namespaces()) do
		if name:lower():find("markview") then
			result[name] = marks(ns)
			for _, mark in ipairs(result[name]) do
				mark[1] = 0
			end
		end
	end
	return result
end

local function render()
	row_calls = {}
	actions.render(buf, { enable = true, hybrid_mode = false })
	assert(row_calls[0], "custom renderer did not run outside the wrapped tables")
end

setup(false)
render()
assert(#marks(table_wrap.ns) == 0 and row_calls[4] and row_calls[8] and row_calls[12])
local legacy = snapshot()

setup(true)
render()

if vim.fn.has("nvim-0.13") == 0 then
	assert(vim.deep_equal(legacy, snapshot()), "enabling table wrapping changed the legacy marks")
else
	assert(not row_calls[4] and not row_calls[8] and not row_calls[12], "custom renderer ran inside a wrapped table")
	assert(#marks(table_wrap.ns) > 0, "presenter did not create marks")

	-- Both hybrid strategies must uncover the whole table, not only the cursor row.
	for _, linewise in ipairs({ false, true }) do
		actions.clear(buf)
		row_calls = {}
		api.nvim_win_set_cursor(0, { 5, 0 })
		local content = require("markview.parser").parse(buf, 0, -1, true)
		actions.handle_hybrid_mode(linewise, buf, api.nvim_buf_line_count(buf), { api.nvim_get_current_win() }, content)
		assert(not row_calls[4] and not row_calls[8])
		assert(#marks(table_wrap.ns) > 0, "unrelated table unexpectedly cleared")
		for _, mark in ipairs(marks(table_wrap.ns)) do
			assert(mark[2] >= 6, "hybrid mode left marks on the raw table")
		end
	end

	render()
	require("markview.renderer").clear(buf, 4, 5, true)
	for _, mark in ipairs(marks(table_wrap.ns)) do
		assert(mark[2] >= 6, "a partial clear left an incomplete grid")
	end

	vim.wo.wrap = false
	render()
	assert(#marks(table_wrap.ns) == 0 and row_calls[4] and row_calls[8] and row_calls[12])

	vim.wo.wrap = true
	local too_wide = ("| x "):rep(api.nvim_win_get_width(0)) .. "|"
	api.nvim_buf_set_lines(buf, 0, -1, true, {
		too_wide, too_wide:gsub("x", "---"), (too_wide:gsub("x", "[fallback](dest)", 1)),
	})
	row_calls = {}
	actions.render(buf, { enable = true, hybrid_mode = false })
	assert(#marks(table_wrap.ns) == 0 and row_calls[2], "too-wide table did not fall back")

	local fixtures = {
		{ { "- item", "", "  " }, "    ", "    " },
		{ { "> quote", ">", "> " }, "▋ ", "▋ ", { ">", "> After the table." } },
		{ { "> - item", ">", ">   " }, "▋     ", "▋     " },
		{ { "- outer", "  - inner", "", "    " }, "      ", "      " },
		{ { "> > quote", "> >", "> > " }, "▋ ▋ ", "▋ ▋ " },
		{ { "- " }, "    ", "  - " },
	}
	for _, fixture in ipairs(fixtures) do
		local source, hanging, top = unpack(fixture)
		local first = #source - 1
		local prefix = table.remove(source)
		local continuation = first == 0 and "  " or prefix
		vim.list_extend(source, {
			prefix .. "| Head | Info |",
			continuation .. "| --- | --- |",
			continuation .. "| a | b |",
		})
		vim.list_extend(source, fixture[4] or {})
		api.nvim_buf_set_lines(buf, 0, -1, true, source)
		actions.render(buf, { enable = true, hybrid_mode = false })
		local width = api.nvim_win_get_width(0) - vim.fn.getwininfo(api.nvim_get_current_win())[1].textoff
		local function check_line(line, expected)
			local text = table.concat(vim.tbl_map(function(chunk) return chunk[1] end, line))
			assert(text:sub(1, #expected) == expected, vim.inspect({ source, expected, text }))
			assert(vim.fn.strdisplaywidth(text) == width)
			if expected:find("▋", 1, true) then
				assert(line[1][2] == "MarkviewBlockQuoteDefault", vim.inspect(line[1]))
			end
		end
		local rows = {}
		for _, mark in ipairs(marks(table_wrap.ns)) do
			local details = mark[4]
			if details.virt_text then
				rows[mark[2]] = true
				check_line(details.virt_text, hanging)
			elseif details.virt_lines then
				for _, line in ipairs(details.virt_lines) do
					check_line(line, details.virt_lines_above and top or hanging)
				end
			elseif details.conceal then
				assert(details.end_col == #source[mark[2] + 1])
			end
		end
		for row = first, first + 2 do
			assert(rows[row], vim.inspect(source))
			local height = api.nvim_win_text_height(0, { start_row = row, end_row = row })
			assert(height.all - height.fill == 1)
		end
		local following_rail = false
		for _, mark in ipairs(marks(require("markview.renderers.markdown").ns)) do
			assert(mark[2] < first or mark[2] > first + 2, "a container decoration leaked onto a table row")
			following_rail = following_rail or mark[2] == first + 3
		end
		if fixture[4] then
			assert(following_rail, "the quote rail on the row after the table was removed")
		end
	end
end

print("table_wrap_spec: all assertions passed")
