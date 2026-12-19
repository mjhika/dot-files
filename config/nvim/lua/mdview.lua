-- mdview: a reading view for markdown.
--
-- The view is a read-only copy of a markdown buffer. Prettier wraps the prose
-- at a fixed width. Tables and code blocks keep their long lines, and 'nowrap'
-- lets you scroll sideways to read them. The source file does not change.
--
--   <localleader>r       open the view at the default width (80)
--   120<localleader>r    open the view, or re-render it, at 120 columns
--   :MdView [width]      the same as a command
--   q                    close the view (in the view only)
--
-- The view re-renders each time you write the source buffer.

local M = {}

M.default_width = 80

local function prettier_bin()
	-- Mason puts its bin folder first on $PATH inside Neovim. Check the folder
	-- directly too, so the lookup does not depend on load order.
	local mason = vim.fn.stdpath("data") .. "/mason/bin/prettier"
	if vim.fn.executable(mason) == 1 then
		return mason
	end
	local found = vim.fn.exepath("prettier")
	if found ~= "" then
		return found
	end
	return nil
end

-- Returns the reflowed lines, or nil and an error message.
local function reflow(lines, width)
	local bin = prettier_bin()
	if not bin then
		return nil, "prettier not found. Run :MasonInstall prettier"
	end
	local result = vim.system({
		bin,
		"--no-config",
		"--no-editorconfig",
		"--parser",
		"markdown",
		"--prose-wrap",
		"always",
		"--print-width",
		tostring(width),
	}, { stdin = table.concat(lines, "\n") .. "\n", text = true }):wait()
	if result.code ~= 0 then
		return nil, result.stderr
	end
	local out = vim.split(result.stdout, "\n", { plain = true })
	if out[#out] == "" then
		table.remove(out)
	end
	return out
end

local function render(view, source, width)
	local lines, err = reflow(vim.api.nvim_buf_get_lines(source, 0, -1, false), width)
	if not lines then
		vim.notify("mdview: " .. err, vim.log.levels.ERROR)
		return false
	end
	vim.bo[view].modifiable = true
	vim.api.nvim_buf_set_lines(view, 0, -1, false, lines)
	vim.bo[view].modifiable = false
	vim.bo[view].modified = false
	vim.b[view].mdview_width = width
	return true
end

-- Re-render a view and keep the cursor and scroll position of each window
-- that shows it.
local function rerender(view, width)
	local source = vim.b[view].mdview_source
	if not (source and vim.api.nvim_buf_is_valid(source)) then
		return
	end
	local views = {}
	for _, win in ipairs(vim.fn.win_findbuf(view)) do
		views[win] = vim.api.nvim_win_call(win, vim.fn.winsaveview)
	end
	render(view, source, width or vim.b[view].mdview_width)
	for win, saved in pairs(views) do
		vim.api.nvim_win_call(win, function()
			vim.fn.winrestview(saved)
		end)
	end
end

-- The nearest heading at or above the cursor, so the view can open there.
local function heading_at_cursor(source)
	local row = vim.api.nvim_win_get_cursor(0)[1]
	local lines = vim.api.nvim_buf_get_lines(source, 0, row, false)
	for i = #lines, 1, -1 do
		if lines[i]:match("^#+%s") then
			return vim.trim(lines[i])
		end
	end
	return nil
end

local function set_view_window_options(win)
	local wo = vim.wo[win]
	wo.wrap = false
	wo.list = false
	wo.colorcolumn = ""
	wo.sidescrolloff = 8
	wo.relativenumber = false
end

function M.open(width)
	local current = vim.api.nvim_get_current_buf()

	-- In a view: re-render at the new width.
	if vim.b[current].mdview_source then
		rerender(current, width)
		return
	end

	local source = current
	width = width or M.default_width

	-- Reuse a view that is already open for this source.
	local existing = vim.b[source].mdview_view
	if existing and vim.api.nvim_buf_is_valid(existing) then
		local wins = vim.fn.win_findbuf(existing)
		if #wins > 0 then
			vim.api.nvim_set_current_win(wins[1])
		else
			vim.cmd("tab sbuffer " .. existing)
			set_view_window_options(0)
		end
		rerender(existing, width)
		return
	end

	local view = vim.api.nvim_create_buf(false, true)
	if not render(view, source, width) then
		vim.api.nvim_buf_delete(view, { force = true })
		return
	end
	local heading = heading_at_cursor(source)

	vim.bo[view].bufhidden = "wipe"
	vim.api.nvim_buf_set_name(view, "mdview://" .. vim.api.nvim_buf_get_name(source))
	vim.b[view].mdview_source = source
	vim.b[source].mdview_view = view
	vim.bo[view].filetype = "markdown"

	vim.cmd("tab sbuffer " .. view)
	set_view_window_options(0)
	vim.keymap.set("n", "q", "<cmd>bwipeout<CR>", { buffer = view, desc = "Close markdown view" })

	if heading then
		local lines = vim.api.nvim_buf_get_lines(view, 0, -1, false)
		for i, line in ipairs(lines) do
			if vim.trim(line) == heading then
				vim.api.nvim_win_set_cursor(0, { i, 0 })
				vim.cmd("normal! zt")
				break
			end
		end
	end

	local group = vim.api.nvim_create_augroup("mdview_" .. view, { clear = true })
	vim.api.nvim_create_autocmd("BufWritePost", {
		group = group,
		buffer = source,
		callback = function()
			if vim.api.nvim_buf_is_valid(view) then
				rerender(view)
			end
		end,
	})
	vim.api.nvim_create_autocmd("BufWipeout", {
		group = group,
		buffer = view,
		callback = function()
			if vim.api.nvim_buf_is_valid(source) then
				vim.b[source].mdview_view = nil
			end
			vim.schedule(function()
				pcall(vim.api.nvim_del_augroup_by_id, group)
			end)
		end,
	})
end

function M.setup(opts)
	opts = opts or {}
	M.default_width = opts.width or M.default_width

	vim.api.nvim_create_user_command("MdView", function(cmd)
		M.open(tonumber(cmd.args))
	end, { nargs = "?", desc = "Open a reflowed markdown reading view" })

	vim.api.nvim_create_autocmd("FileType", {
		group = vim.api.nvim_create_augroup("mdview", { clear = true }),
		pattern = "markdown",
		callback = function(args)
			vim.keymap.set("n", "<localleader>r", function()
				M.open(vim.v.count > 0 and vim.v.count or nil)
			end, { buffer = args.buf, desc = "Markdown [R]eading view ([count] = width)" })
		end,
	})
end

return M
