local M = {}

local state = {
	buf = nil,
	win = nil,
	job_id = nil,
	prev_win = nil,
	finished = false,
}

local function is_valid_win(win)
	return win ~= nil and vim.api.nvim_win_is_valid(win)
end

local function is_valid_buf(buf)
	return buf ~= nil and vim.api.nvim_buf_is_valid(buf)
end

local function stop_running_job()
	if state.job_id ~= nil then
		pcall(vim.fn.jobstop, state.job_id)
		state.job_id = nil
	end
end

local function close_existing()
	stop_running_job()
	if is_valid_win(state.win) and #vim.api.nvim_tabpage_list_wins(0) > 1 then
		pcall(vim.api.nvim_win_close, state.win, true)
	end
	if is_valid_buf(state.buf) then
		pcall(vim.api.nvim_buf_delete, state.buf, { force = true })
	end
	state.win = nil
	state.buf = nil
end

-- Closes the runner window/buffer and sends focus back to wherever the
-- user ran the command from (falls back to the first other window).
local function return_to_code()
	stop_running_job()

	local win_to_close = state.win
	local buf_to_wipe = state.buf
	local prev_win = state.prev_win

	state.win = nil
	state.buf = nil
	state.finished = false
	state.prev_win = nil

	if is_valid_win(win_to_close) and #vim.api.nvim_tabpage_list_wins(0) > 1 then
		pcall(vim.api.nvim_win_close, win_to_close, true)
	end
	if is_valid_buf(buf_to_wipe) then
		pcall(vim.api.nvim_buf_delete, buf_to_wipe, { force = true })
	end

	if is_valid_win(prev_win) then
		pcall(vim.api.nvim_set_current_win, prev_win)
	end
end

local function open_terminal(cmd)
	local return_win = vim.api.nvim_get_current_win()

	close_existing()

	vim.cmd("botright split")
	state.win = vim.api.nvim_get_current_win()
	state.prev_win = return_win
	state.finished = false
	vim.cmd("resize 20")

	local ok, job_id
	local function on_exit()
		state.job_id = nil
		state.finished = true
	end
	if vim.fn.has("nvim-0.11") == 1 then
		ok, job_id = pcall(vim.fn.jobstart, cmd, {
			term = true,
			on_exit = on_exit,
		})
	else
		ok, job_id = pcall(vim.fn.termopen, cmd, {
			on_exit = on_exit,
		})
	end

	state.buf = vim.api.nvim_get_current_buf()

	if ok then
		state.job_id = job_id
	end

	local this_buf = state.buf
	vim.api.nvim_create_autocmd("BufWipeout", {
		buffer = this_buf,
		once = true,
		callback = function()
			if state.buf == this_buf then
				state.buf = nil
				state.win = nil
				state.job_id = nil
				state.finished = false
				state.prev_win = nil
			end
		end,
	})

	-- Pressing Enter once the program has finished closes the runner and
	-- returns focus to the code. While the job is still running, Enter is
	-- left alone so it can still reach interactive programs (REPLs, Flutter
	-- CLI prompts, etc).
	local function maybe_close_on_enter()
		if state.finished and state.buf == this_buf then
			return_to_code()
		else
			-- Not finished yet: pass a literal <CR> through to the terminal.
			local chan = state.job_id
			if chan ~= nil then
				pcall(vim.fn.chansend, chan, "\r")
			end
		end
	end

	vim.keymap.set({ "n", "t" }, "<CR>", maybe_close_on_enter, {
		buffer = this_buf,
		desc = "Close runner and return to code (when finished)",
	})

	vim.cmd("startinsert")
end

local project_runners = {
	rust = function()
		local cargo_toml = vim.fn.findfile("Cargo.toml", ".;")
		if cargo_toml ~= "" then
			return "cargo run"
		end
		local file = vim.fn.expand("%:p")
		return "rustc " .. vim.fn.shellescape(file) .. " -o /tmp/nvim_rust_run && /tmp/nvim_rust_run"
	end,
	dart = function()
		local pubspec = vim.fn.findfile("pubspec.yaml", ".;")
		local file = vim.fn.expand("%:p")
		if pubspec ~= "" then
			local content = vim.fn.readfile(pubspec)
			for _, line in ipairs(content) do
				if line:match("^%s*flutter:%s*$") then
					vim.notify(
						"This looks like a Flutter project. Use <F5> (FlutterRun) to run with hot reload.",
						vim.log.levels.INFO
					)
					return nil
				end
			end
			return "dart run " .. vim.fn.shellescape(file)
		end
		return "dart run " .. vim.fn.shellescape(file)
	end,
}

local simple_runners = {
	python = function(file)
		return "python3 " .. vim.fn.shellescape(file)
	end,
	sh = function(file)
		return "bash " .. vim.fn.shellescape(file)
	end,
	bash = function(file)
		return "bash " .. vim.fn.shellescape(file)
	end,
	lua = function(file)
		return "lua " .. vim.fn.shellescape(file)
	end,
	go = function(file)
		return "go run " .. vim.fn.shellescape(file)
	end,
	c = function(file)
		return "gcc " .. vim.fn.shellescape(file) .. " -o /tmp/nvim_c_run && /tmp/nvim_c_run"
	end,
	cpp = function(file)
		return "g++ " .. vim.fn.shellescape(file) .. " -o /tmp/nvim_cpp_run && /tmp/nvim_cpp_run"
	end,
	cs = function(file)
		return "dotnet run"
	end,
}

function M.run(flags)
	flags = flags and (" " .. flags) or ""
	vim.cmd("silent! write")

	local ft = vim.bo.filetype
	local file = vim.fn.expand("%:p")
	local cmd

	if project_runners[ft] then
		cmd = project_runners[ft]()
		if cmd == nil then
			return
		end
	elseif simple_runners[ft] then
		cmd = simple_runners[ft](file)
	else
		local first_line = vim.fn.getline(1)
		if first_line:match("^#!") then
			cmd = vim.fn.shellescape(file)
		else
			vim.notify("No runner configured for filetype: " .. ft, vim.log.levels.WARN)
			return
		end
	end

	open_terminal(cmd .. flags)
end

function M.stop()
	if state.job_id == nil then
		vim.notify("No runner job is currently active", vim.log.levels.INFO)
		return
	end
	stop_running_job()
	vim.notify("Runner stopped", vim.log.levels.INFO)
end

function M.toggle_window()
	if is_valid_win(state.win) then
		if #vim.api.nvim_tabpage_list_wins(0) > 1 then
			vim.api.nvim_win_close(state.win, true)
		end
		state.win = nil
		return
	end
	if is_valid_buf(state.buf) then
		vim.cmd("botright split")
		state.win = vim.api.nvim_get_current_win()
		vim.cmd("vertical resize 90")
		vim.api.nvim_win_set_buf(state.win, state.buf)
		vim.cmd("startinsert")
	else
		vim.notify("No runner output to show", vim.log.levels.INFO)
	end
end

return M
