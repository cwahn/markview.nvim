local M = {}
local display_width = vim.fn.strdisplaywidth

--- Build a fixed hanging prefix for a table from its container ancestry and
--- the source header's leading columns. The list continuation's whitespace
--- already includes the marker offset; replace only the indentation that
--- Markview's add_padding would conceal and replace.
function M.build(buffer, node, containers)
	local chain = {}
	local ancestor = node:parent()
	while ancestor do
		if ancestor:type() == "list_item" or ancestor:type() == "block_quote" then
			chain[#chain + 1] = ancestor
		end
		ancestor = ancestor:parent()
	end
	if #chain == 0 then
		return {}, {}, 0
	end

	local markdown = require("markview.renderers.markdown")
	local row, col = node:start()
	local raw = vim.api.nvim_buf_get_lines(buffer, row, row + 1, true)[1]:sub(1, col)
	local continuation, top, used, pos = {}, {}, 0, 1
	local list_item

	local function both(text, hl)
		if text ~= "" then
			local run = { text = text, hl = hl }
			continuation[#continuation + 1] = run
			top[#top + 1] = run
		end
	end

	local function indent(last)
		local segment = raw:sub(pos, last)
		local delta, marker, hl = 0
		if list_item then
			delta, marker, hl = markdown.list_prefix(buffer, list_item)
		end
		local width = math.max(0, display_width(segment, used) + delta)
		-- When the table is the first content of the item (`- | ...`),
		-- retain its bullet once, above a hanging indent of the same width.
		local lead, source_marker = segment:match("^([ \t]*)(%S.-)[ \t]*$")
		if source_marker then
			local before = math.max(0, display_width(lead, used) + delta)
			marker = (source_marker == (list_item and list_item.marker) and marker ~= "" and marker) or source_marker
			width = math.max(width, before + display_width(marker) + 1)
			top[#top + 1] = { text = (" "):rep(before) }
			top[#top + 1] = { text = marker, hl = hl }
			top[#top + 1] = { text = (" "):rep(width - before - display_width(marker)) }
			continuation[#continuation + 1] = { text = (" "):rep(width) }
		else
			both((" "):rep(width))
		end
		used = used + width
		list_item = nil
	end

	for i = #chain, 1, -1 do
		local container = chain[i]
		local item = containers[container:id()]
		if container:type() == "list_item" then
			-- Consecutive list levels share a source indent; the innermost
			-- list item is the one whose padding replaces that indent.
			list_item = item
		else
			local rail_col = raw:find(">", pos, true) or pos
			indent(rail_col - 1)
			local rail, hl = ">"
			if item then
				rail, hl = markdown.quote_rail(buffer, item, row)
			end
			both(rail, hl)
			both(" ")
			used = used + display_width(rail .. " ", used)
			pos = rail_col + 1
			if raw:sub(pos, pos):match("[ \t]") then
				pos = pos + 1
			end
		end
	end
	indent(#raw)
	return continuation, top, used
end

return M
