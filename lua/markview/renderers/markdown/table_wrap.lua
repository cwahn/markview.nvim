local M = {}
local api = vim.api
local spec = require("markview.spec")
local utils = require("markview.utils")

M.ns = api.nvim_create_namespace("markview_table_wrap")

local supported = vim.fn.has("nvim-0.13") == 1
local cache, rendered = {}, {}

function M.enabled()
	if not supported then
		return false
	end
	local config = spec.get({ "markdown", "tables" })
	return type(config) == "table" and config.wrap == true
end

function M.window(buffer)
	if M.enabled() then
		-- Extmarks are buffer-local. Like the legacy renderer, use the
		-- current window if possible, otherwise the first displaying it.
		local win = utils.buf_getwin(buffer)
		if win and vim.wo[win].wrap then
			return win
		end
	end
end

local function virtual_text(line, prefix)
	local chunks = {}
	for _, run in ipairs(prefix) do
		chunks[#chunks + 1] = { run.text, utils.set_hl(run.hl) }
	end
	for _, run in ipairs(line) do
		chunks[#chunks + 1] = { run.text, utils.set_hl(run.hl) }
	end
	return chunks
end

-- Claim rows before dispatching any renderer. Raw hybrid tables still claim
-- their rows so custom inline renderers cannot conceal bits of the source.
function M.plan(buffer, items, edits)
	local win = M.window(buffer)
	if not win or not items or (spec.get({ "renderers" }, { fallback = {} })).markdown_table then
		return
	end
	local info = vim.fn.getwininfo(win)[1]
	local width = api.nvim_win_get_width(win) - info.textoff
	local height = api.nvim_win_get_height(win)
	local tick = api.nvim_buf_get_changedtick(buffer)
	local revision = cache[buffer]
	if not revision or revision.tick ~= tick or revision.width ~= width then
		revision = { tick = tick, width = width, tables = {} }
		cache[buffer] = revision
	end

	local layouts, owned_rows = {}, {}
	local containers = {}
	for _, item in ipairs(items) do
		if item.node and (item.class == "markdown_list_item" or item.class == "markdown_block_quote") then
			containers[item.node:id()] = item
		end
	end
	for _, item in ipairs(items) do
		if item.class == "markdown_table" and item.node then
			local config = spec.get({ "markdown", "tables" }, { eval_args = { buffer, item } })
			if config and config.wrap == true then
				local first = item.range.row_start
				local style = { parts = config.parts, hl = config.hl }
				local prefix, top, prefix_width =
					require("markview.renderers.markdown.table_prefix").build(buffer, item.node, containers)
				local available = width - prefix_width
				local cached = revision.tables[first]
				if not cached or cached.available ~= available or not vim.deep_equal(cached.style, style) then
					cached = {
						available = available,
						style = vim.deepcopy(style),
						grid = require("markview.renderers.markdown.table_layout").layout(item.node, available, {
							source = buffer, tables = style,
						}),
					}
					revision.tables[first] = cached
				end
				if cached.grid then
					-- A quoted table can end with a block_continuation on the
					-- next line. Do not claim the quote-only row after the grid.
					local last = first
					for row in pairs(cached.grid.row_spans) do
						last = math.max(last, row)
					end
					local raw = false
					for _, edit in ipairs(edits or {}) do
						raw = raw or (first <= edit[2] and last >= edit[1])
					end
					layouts[item] = {
						grid = cached.grid, first = first, last = last, tick = tick, height = height, raw = raw,
						prefix = prefix, top = top,
					}
					for row in pairs(cached.grid.row_spans) do
						owned_rows[row] = layouts[item]
					end
				end
			end
		end
	end
	if next(layouts) then
		return { layouts = layouts, rows = owned_rows }
	end
end

function M.render(buffer, entry)
	if entry.raw then
		return
	end
	local tables = rendered[buffer] or {}
	rendered[buffer] = tables
	if tables[entry.first] then
		return -- Multiple windows can supply overlapping partial parse ranges.
	end
	tables[entry.first] = entry

	local grid = entry.grid
	local source = api.nvim_buf_get_lines(buffer, entry.first, entry.last + 1, false)
	local rows = vim.tbl_keys(grid.row_spans)
	table.sort(rows)

	api.nvim_buf_set_extmark(buffer, M.ns, entry.first, 0, {
		virt_lines_above = true, virt_lines = { virtual_text(grid.lines[1], entry.top) },
	})
	for i, row in ipairs(rows) do
		local span = grid.row_spans[row]
		-- The delimiter owns the header rule. The body rules (and the
		-- bottom border) are the lines between/after the remaining spans.
		local after = rows[i + 1] and grid.row_spans[rows[i + 1]][1] - 1 or #grid.lines
		api.nvim_buf_set_extmark(buffer, M.ns, row, 0, {
			end_col = #source[row - entry.first + 1],
			conceal = "", priority = 200, undo_restore = false, invalidate = true,
		})
		api.nvim_buf_set_extmark(buffer, M.ns, row, 0, {
			virt_text_pos = "inline", virt_text = virtual_text(grid.lines[span[1]], entry.prefix),
			priority = 201, undo_restore = false,
		})

		local below = {}
		if span[2] - span[1] + 1 > entry.height - 2 and span[2] > span[1] then
			below[1] = virtual_text({
				{ text = ("… %d more lines — :Markview tableExpand"):format(span[2] - span[1]), hl = "Comment" },
			}, entry.prefix)
		else
			for line = span[1] + 1, span[2] do
				below[#below + 1] = virtual_text(grid.lines[line], entry.prefix)
			end
		end
		for line = span[2] + 1, after do
			below[#below + 1] = virtual_text(grid.lines[line], entry.prefix)
		end
		if #below > 0 then
			api.nvim_buf_set_extmark(buffer, M.ns, row, 0, { virt_lines = below, undo_restore = false })
		end
	end
end

function M.clear(buffer, from, to)
	local tables = rendered[buffer]
	if not tables then
		return
	end
	if (not from or from == 0) and (not to or to == -1) then
		api.nvim_buf_clear_namespace(buffer, M.ns, 0, -1)
		rendered[buffer] = nil
		return
	end
	for first, entry in pairs(tables) do
		if (not to or to == -1 or first < to) and entry.last >= (from or 0) then
			api.nvim_buf_clear_namespace(buffer, M.ns, first, entry.last + 1)
			tables[first] = nil
		end
	end
end

function M.forget(buffer)
	cache[buffer], rendered[buffer] = nil, nil
end

function M.expand()
	local buffer = api.nvim_get_current_buf()
	local row = api.nvim_win_get_cursor(0)[1] - 1
	local function at_cursor()
		for _, entry in pairs(rendered[buffer] or {}) do
			if entry.grid.row_spans[row] then
				return entry
			end
		end
	end
	local entry = M.window(buffer) and at_cursor()
	if entry and entry.tick ~= api.nvim_buf_get_changedtick(buffer) then
		require("markview.actions").render(buffer)
		entry = at_cursor()
	end
	if not entry then
		vim.notify("Markview: no wrapped table under the cursor", vim.log.levels.INFO)
		return
	end

	local grid = entry.grid
	local scratch = api.nvim_create_buf(false, true)
	vim.bo[scratch].bufhidden = "wipe"
	local lines, styled = {}, {}
	for i, line in ipairs(grid.lines) do
		styled[i] = vim.list_extend(vim.list_extend({}, i == 1 and entry.top or entry.prefix), line)
		local chunks = {}
		for j, run in ipairs(styled[i]) do
			chunks[j] = run.text
		end
		lines[i] = table.concat(chunks)
	end
	api.nvim_buf_set_lines(scratch, 0, -1, false, lines)
	vim.bo[scratch].modifiable = false
	vim.bo[scratch].readonly = true
	for i, line in ipairs(styled) do
		local col = 0
		for _, run in ipairs(line) do
			if run.hl then
				api.nvim_buf_set_extmark(scratch, M.ns, i - 1, col, {
					end_col = col + #run.text, hl_group = utils.set_hl(run.hl),
				})
			end
			col = col + #run.text
		end
	end
	local win = api.nvim_open_win(scratch, true, { split = "below", win = 0 })
	vim.wo[win].wrap = true
	vim.wo[win].number = false
	vim.wo[win].relativenumber = false
	vim.wo[win].signcolumn = "no"
	vim.wo[win].foldcolumn = "0"
	vim.wo[win].list = false
	api.nvim_win_set_cursor(win, { grid.row_spans[row][1], 0 })
	vim.cmd.normal({ "zt", bang = true })
	vim.keymap.set("n", "q", "<cmd>close<CR>", { buffer = scratch, nowait = true })
end

return M
