local M = {}

local config = require("xg.config")
local providers = require("xg.providers")

local state = {
  out_buf = nil,
  out_win = nil,
  in_buf = nil,
  in_win = nil,
  target = nil,
  mode = "q",
  busy = false,
  job = nil,
  spin_timer = nil,
  spin_idx = 0,
  W = 0,
  R = 0,
  C = 0,
}

local MIN_OUT = 4
local MAX_OUT = 40

local out_ns = vim.api.nvim_create_namespace("xg_out")
local spin_ns = vim.api.nvim_create_namespace("xg_spin")
local input_hl_ns = vim.api.nvim_create_namespace("xg_input_hl")

local SPIN_FRAMES = {
  "█░░░░░░",
  "██░░░░░",
  "███░░░░",
  "████░░░",
  "█████░░",
  "██████░",
  "███████",
  "░██████",
  "░░█████",
  "░░░████",
  "░░░░███",
  "░░░░░██",
  "░░░░░░█",
}

vim.api.nvim_set_hl(0, "XGUser", { fg = "#98c379", bold = true })
vim.api.nvim_set_hl(0, "XGSpin", { fg = "#e5c07b", bold = true })

local stop_thinking

local function notify(msg, level)
  vim.notify(msg, level or vim.log.levels.INFO, { title = "XG" })
end

local function valid_buf(buf)
  return buf and vim.api.nvim_buf_is_valid(buf)
end

local function valid_win(win)
  return win and vim.api.nvim_win_is_valid(win)
end

local function render_thinking()
  if not valid_buf(state.out_buf) then
    return
  end
  local n = vim.api.nvim_buf_line_count(state.out_buf)
  local row = math.max(0, n - 1)
  local frame = SPIN_FRAMES[(state.spin_idx % #SPIN_FRAMES) + 1]
  state.spin_idx = state.spin_idx + 1
  pcall(vim.api.nvim_buf_set_extmark, state.out_buf, spin_ns, row, 0, {
    id = 1,
    virt_text = { { " thinking ", "Comment" }, { "[" .. frame .. "]", "XGSpin" } },
    virt_text_pos = "eol",
  })
end

local function start_thinking()
  stop_thinking()
  state.spin_idx = 0
  render_thinking()
  local uv = vim.uv or vim.loop
  state.spin_timer = uv.new_timer()
  state.spin_timer:start(0, 110, vim.schedule_wrap(function()
    if not state.busy then
      stop_thinking()
      return
    end
    render_thinking()
  end))
end

stop_thinking = function()
  if state.spin_timer then
    pcall(function()
      state.spin_timer:stop()
      state.spin_timer:close()
    end)
    state.spin_timer = nil
  end
  if valid_buf(state.out_buf) then
    pcall(vim.api.nvim_buf_clear_namespace, state.out_buf, spin_ns, 0, -1)
  end
end

local function close()
  stop_thinking()
  if state.job then
    pcall(function()
      state.job:kill(9)
    end)
    state.job = nil
  end
  if valid_win(state.in_win) then
    vim.api.nvim_win_close(state.in_win, true)
  end
  if valid_win(state.out_win) then
    vim.api.nvim_win_close(state.out_win, true)
  end
  state.in_win = nil
  state.out_win = nil
  state.in_buf = nil
  state.out_buf = nil
  state.busy = false
end

local function project_dir(path)
  if not path or path == "" then
    return vim.fn.getcwd()
  end
  local root = vim.fs.root(path, { ".git", "package.json", "go.mod", "pyproject.toml", "Cargo.toml", "Makefile" })
  if root and root ~= "" then
    return root
  end
  local dir = vim.fs.dirname(path)
  if dir and dir ~= "" then
    return dir
  end
  return vim.fn.getcwd()
end

local function capture_target()
  local win = vim.api.nvim_get_current_win()
  local buf = vim.api.nvim_get_current_buf()
  local path = vim.api.nvim_buf_get_name(buf)
  local pos = vim.api.nvim_win_get_cursor(win)
  local mode = vim.fn.mode()
  local sel = nil
  if mode == "v" or mode == "V" or mode == "\22" then
    local vpos = vim.fn.getpos("v")
    local cpos = vim.fn.getpos(".")
    local srow, scol = vpos[2], vpos[3]
    local erow, ecol = cpos[2], cpos[3]
    if srow > erow or (srow == erow and scol > ecol) then
      srow, erow, scol, ecol = erow, srow, ecol, scol
    end
    sel = { srow = srow, scol = scol, erow = erow, ecol = ecol }
  end
  return {
    win = win,
    buf = buf,
    path = path,
    row = pos[1],
    col = pos[2],
    selection = sel,
    ft = vim.bo[buf].filetype,
    cwd = project_dir(path),
  }
end

local function layout()
  if not valid_win(state.out_win) or not valid_win(state.in_win) or not valid_buf(state.out_buf) then
    return
  end
  local lines = vim.api.nvim_buf_line_count(state.out_buf)
  local out_h = math.max(MIN_OUT, math.min(MAX_OUT, lines))
  local W = state.W

  local max_total = vim.o.lines - 4
  if out_h + 3 > max_total then
    out_h = math.max(MIN_OUT, max_total - 3)
  end

  local R = math.max(1, math.floor((vim.o.lines - (out_h + 5)) / 2))
  local C = math.max(1, math.floor((vim.o.columns - W) / 2))
  state.R, state.C = R, C
  local in_row = R + out_h + 2

  pcall(vim.api.nvim_win_set_config, state.out_win, {
    relative = "editor",
    width = W,
    height = out_h,
    row = R,
    col = C,
    style = "minimal",
    border = "rounded",
    title = " XG ",
    title_pos = "center",
  })
  pcall(vim.api.nvim_win_set_config, state.in_win, {
    relative = "editor",
    width = W,
    height = 1,
    row = in_row,
    col = C,
    style = "minimal",
    border = "rounded",
    zindex = 60,
  })
end

local function set_out(lines)
  if not valid_buf(state.out_buf) then
    return
  end
  vim.bo[state.out_buf].modifiable = true
  vim.api.nvim_buf_set_lines(state.out_buf, 0, -1, false, lines)
  vim.bo[state.out_buf].modifiable = false
  layout()
end

local function append_out(lines, hl)
  if not valid_buf(state.out_buf) then
    return
  end
  vim.bo[state.out_buf].modifiable = true
  local existing = vim.api.nvim_buf_get_lines(state.out_buf, 0, -1, false)
  local is_empty = (#existing == 0) or (#existing == 1 and existing[1] == "")
  local start = is_empty and 0 or #existing
  if is_empty then
    vim.api.nvim_buf_set_lines(state.out_buf, 0, -1, false, lines)
  else
    vim.api.nvim_buf_set_lines(state.out_buf, -1, -1, false, lines)
  end
  vim.bo[state.out_buf].modifiable = false
  if hl then
    for i = 0, #lines - 1 do
      pcall(vim.api.nvim_buf_set_extmark, state.out_buf, out_ns, start + i, 0, {
        line_hl_group = hl,
      })
    end
  end
  layout()
  if valid_win(state.out_win) then
    local n = vim.api.nvim_buf_line_count(state.out_buf)
    pcall(vim.api.nvim_win_set_cursor, state.out_win, { n, 0 })
  end
end

local function get_prompt()
  if not valid_buf(state.in_buf) then
    return ""
  end
  local lines = vim.api.nvim_buf_get_lines(state.in_buf, 0, 1, false)
  return lines[1] or ""
end

local function set_prompt(text)
  if not valid_buf(state.in_buf) then
    return
  end
  vim.api.nvim_buf_set_lines(state.in_buf, 0, -1, false, { text or "" })
  if valid_win(state.in_win) then
    pcall(vim.api.nvim_win_set_cursor, state.in_win, { 1, #((text or "")) })
  end
end

local function mode_label()
  if state.mode == "e" then
    return "edit"
  end
  return "ask"
end

local function render_input()
  if not valid_buf(state.in_buf) then
    return
  end
  local ns = vim.api.nvim_create_namespace("xg_prompt")
  vim.api.nvim_buf_clear_namespace(state.in_buf, ns, 0, -1)
  vim.api.nvim_buf_clear_namespace(state.in_buf, input_hl_ns, 0, -1)
  local text = get_prompt()
  if text ~= "" then
    pcall(vim.api.nvim_buf_set_extmark, state.in_buf, input_hl_ns, 0, 0, {
      end_col = #text,
      hl_group = "XGUser",
    })
  end
  if text == "" then
    local hint = "ask anything...  (/e edit · /q ask · /c close · /config)"
    if state.mode == "e" then
      hint = "edit prompt...  (/q ask · /c close)"
    end
    vim.api.nvim_buf_set_extmark(state.in_buf, ns, 0, 0, {
      virt_text = { { hint, "Comment" } },
      virt_text_pos = "overlay",
    })
  end
  vim.api.nvim_buf_set_extmark(state.in_buf, ns, 0, 0, {
    virt_text = { { " " .. mode_label() .. " ", "DiagnosticInfo" } },
    virt_text_pos = "right_align",
  })
end

local function build_edit_prompt(user_prompt)
  local t = state.target
  local path = (t and t.path ~= "") and t.path or "(unsaved buffer)"
  local loc = (t and t.row) and string.format(" (cursor line %d)", t.row) or ""
  local sel = ""
  if t and t.selection then
    sel = string.format("\nSelection: lines %d-%d", t.selection.srow, t.selection.erow)
  end
  return table.concat({
    "Edit the current file in place.",
    "File: " .. path .. loc,
    "Filetype: " .. ((t and t.ft) or ""),
    sel,
    "Request: " .. user_prompt,
    "Apply the changes directly to this file. Do not just explain unless necessary.",
  }, "\n")
end

local function build_question_prompt(user_prompt)
  local t = state.target
  local path = (t and t.path ~= "") and t.path or "(no file)"
  local sel = ""
  if t and t.selection then
    sel = string.format("\nSelection: lines %d-%d", t.selection.srow, t.selection.erow)
  end
  return table.concat({
    "Answer the question. Do not run tools to edit files unless absolutely necessary for answering.",
    "Current file: " .. path,
    "Filetype: " .. ((t and t.ft) or ""),
    sel,
    "Question: " .. user_prompt,
  }, "\n")
end

local function submit()
  if state.busy then
    notify("XG is working...", vim.log.levels.WARN)
    return
  end
  local prompt = vim.trim(get_prompt())
  if prompt == "" then
    return
  end

  if prompt == "/config" then
    close()
    config.open_float()
    return
  end
  if prompt == "/c" then
    close()
    return
  end
  if prompt == "/q" then
    state.mode = "q"
    set_prompt("")
    render_input()
    return
  end
  if prompt == "/e" then
    state.mode = "e"
    set_prompt("")
    render_input()
    return
  end

  if state.mode == "e" then
    local cfg = config.current or config.load()
    local provider = providers.get(cfg.provider)
    if not provider or not provider.edit then
      notify("Provider '" .. tostring(cfg.provider) .. "' does not support edit mode", vim.log.levels.ERROR)
      return
    end
    local t = state.target
    local edit_prompt = build_edit_prompt(prompt)
    close()
    if t and valid_buf(t.buf) then
      vim.api.nvim_buf_call(t.buf, function()
        pcall(vim.cmd, "silent! update")
      end)
    end
    notify("Editing " .. vim.fn.fnamemodify((t and t.path) or "buffer", ":t"))
    provider.edit(edit_prompt, t, cfg, function(res)
      vim.schedule(function()
        if t and valid_buf(t.buf) then
          vim.api.nvim_buf_call(t.buf, function()
            pcall(vim.cmd, "silent! checktime")
          end)
        end
        if res.code == 0 then
          notify("Edit done")
        else
          local msg = vim.trim((res.stderr and res.stderr ~= "" and res.stderr) or res.stdout or ("exit " .. tostring(res.code)))
          if #msg > 300 then
            msg = msg:sub(1, 300) .. "..."
          end
          notify("Edit failed: " .. msg, vim.log.levels.ERROR)
        end
      end)
    end)
    return
  end

  local cfg = config.current or config.load()
  local provider = providers.get(cfg.provider)
  if not provider or not provider.run then
    notify("Unknown provider '" .. tostring(cfg.provider) .. "' (run :XG config)", vim.log.levels.ERROR)
    return
  end

  state.busy = true
  append_out({ "› " .. prompt }, "XGUser")
  append_out({ "" })
  set_prompt("")
  render_input()
  start_thinking()

  local q_prompt = build_question_prompt(prompt)
  provider.run(q_prompt, state.target, cfg, function(res)
    state.busy = false
    stop_thinking()
    if not valid_buf(state.out_buf) then
      return
    end
    local stdout = vim.trim(res.stdout or "")
    local stderr = vim.trim(res.stderr or "")
    local text
    if res.code ~= 0 or (stderr ~= "" and stdout == "") then
      local detail = stderr ~= "" and stderr
        or (stdout ~= "" and stdout)
        or (res.code == 127 and "provider command not found (is it installed?)")
        or ("provider exited with code " .. tostring(res.code))
      if not detail:lower():find("error", 1, true) then
        detail = "Prompt Error: " .. detail
      end
      text = detail
    elseif stdout == "" then
      text = "(no response)\n\n"
        .. "nvim-XG only sees the current buffer/file and selection for this request. "
        .. "It has no access to earlier chat sessions, so asking it to recall a previous "
        .. "conversation returns nothing. Try rephrasing or put the needed context in the file."
    else
      text = stdout
    end
    text = text:gsub("\r", "")
    local lines = vim.split(text, "\n", { plain = true })
    if #lines == 0 or (#lines == 1 and lines[1] == "") then
      lines = { "(no response)" }
    end
    append_out(lines)
    append_out({ "" })
    if valid_win(state.in_win) then
      pcall(vim.api.nvim_set_current_win, state.in_win)
      vim.cmd("startinsert")
    end
  end)
end

function M.open()
  if valid_win(state.in_win) and valid_win(state.out_win) then
    vim.api.nvim_set_current_win(state.in_win)
    vim.cmd("startinsert")
    return
  end
  close()

  state.target = capture_target()
  state.mode = "q"
  state.busy = false

  local W = math.max(56, math.floor(vim.o.columns * 0.52))
  local out_h = MIN_OUT
  local total = out_h + 3
  local R = math.max(1, math.floor((vim.o.lines - total) / 2) - 2)
  local C = math.max(1, math.floor((vim.o.columns - W) / 2))
  state.W, state.R, state.C = W, R, C

  local out_buf = vim.api.nvim_create_buf(false, true)
  state.out_buf = out_buf
  vim.bo[out_buf].buftype = "nofile"
  vim.bo[out_buf].bufhidden = "wipe"
  vim.bo[out_buf].swapfile = false
  vim.bo[out_buf].filetype = "markdown"

  local out_win = vim.api.nvim_open_win(out_buf, false, {
    relative = "editor",
    width = W,
    height = out_h,
    row = R,
    col = C,
    style = "minimal",
    border = "rounded",
    title = " XG ",
    title_pos = "center",
    focusable = true,
  })
  state.out_win = out_win
  vim.wo[out_win].wrap = true
  vim.wo[out_win].linebreak = true
  vim.wo[out_win].cursorline = false
  vim.wo[out_win].signcolumn = "no"
  vim.wo[out_win].number = false
  vim.wo[out_win].relativenumber = false
  vim.wo[out_win].spell = false
  vim.wo[out_win].winhl = "Normal:NormalFloat,FloatBorder:FloatBorder"

  local in_buf = vim.api.nvim_create_buf(false, true)
  state.in_buf = in_buf
  vim.bo[in_buf].buftype = "nofile"
  vim.bo[in_buf].bufhidden = "wipe"
  vim.bo[in_buf].swapfile = false
  vim.bo[in_buf].filetype = "xgprompt"

  local in_row = R + out_h + 2
  local in_win = vim.api.nvim_open_win(in_buf, true, {
    relative = "editor",
    width = W,
    height = 1,
    row = in_row,
    col = C,
    style = "minimal",
    border = "rounded",
    focusable = true,
    zindex = 60,
  })
  state.in_win = in_win
  vim.wo[in_win].wrap = false
  vim.wo[in_win].cursorline = false
  vim.wo[in_win].signcolumn = "no"
  vim.wo[in_win].number = false
  vim.wo[in_win].relativenumber = false
  vim.wo[in_win].spell = false
  vim.wo[in_win].winhl = "Normal:NormalFloat,FloatBorder:FloatBorder"

  set_out({ "" })
  set_prompt("")
  layout()
  render_input()

  local opts = { buffer = in_buf, silent = true, nowait = true }
  vim.keymap.set("i", "<CR>", function()
    submit()
  end, opts)
  vim.keymap.set("n", "<CR>", function()
    submit()
  end, opts)
  vim.keymap.set("i", "<C-c>", function()
    close()
  end, opts)
  vim.keymap.set("n", "q", function()
    close()
  end, opts)
  vim.keymap.set("n", "<Esc>", function()
    close()
  end, opts)

  vim.api.nvim_create_autocmd({ "TextChangedI", "TextChanged" }, {
    buffer = in_buf,
    callback = function()
      render_input()
    end,
  })

  vim.api.nvim_create_autocmd("WinClosed", {
    buffer = out_buf,
    callback = function()
      if valid_win(state.in_win) or valid_win(state.out_win) then
        close()
      end
    end,
  })
  vim.api.nvim_create_autocmd("WinClosed", {
    buffer = in_buf,
    callback = function()
      if valid_win(state.in_win) or valid_win(state.out_win) then
        close()
      end
    end,
  })

  vim.cmd("startinsert")
end

function M.setup(opts)
  config.current = config.load(opts or {})
  vim.api.nvim_create_user_command("XG", function(args)
    if args.args == "config" then
      config.open_float()
      return
    end
    M.open()
  end, { nargs = "?", desc = "Open XG prompt (:XG config to edit config)" })
end

M.register_provider = providers.register
M.context = capture_target

return M
