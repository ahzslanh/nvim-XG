local M = {}

local function data_dir()
  return vim.fn.stdpath("data") .. "/nvim-XG"
end

function M.path()
  return data_dir() .. "/config.jsonc"
end

function M.defaults()
  return {
    provider = "claude",
    providers = {
      claude = {},
      codex = {},
      gemini = {},
      openai = {
        api_key = "",
        model = "gpt-4o-mini",
      },
    },
  }
end

local TEMPLATE = [[
{
  // Active provider. Available: __AVAILABLE__
  "provider": __PROVIDER__,

  // Per-provider settings. Fill in an API key where required.
  "providers": {
    "claude": {},
    "codex": {},
    "gemini": {},
    "openai": {
      "api_key": "",
      "model": "gpt-4o-mini"
    }
  }
}
]]

local function strip_jsonc(s)
  local out = {}
  local i, n = 1, #s
  local in_str, esc = false, false
  while i <= n do
    local c = s:sub(i, i)
    if in_str then
      out[#out + 1] = c
      if esc then
        esc = false
      elseif c == "\\" then
        esc = true
      elseif c == '"' then
        in_str = false
      end
      i = i + 1
    elseif c == '"' then
      in_str = true
      out[#out + 1] = c
      i = i + 1
    elseif c == "/" and s:sub(i + 1, i + 1) == "/" then
      while i <= n and s:sub(i, i) ~= "\n" do
        i = i + 1
      end
    elseif c == "/" and s:sub(i + 1, i + 1) == "*" then
      i = i + 2
      while i <= n and not (s:sub(i, i) == "*" and s:sub(i + 1, i + 1) == "/") do
        i = i + 1
      end
      i = i + 2
    else
      out[#out + 1] = c
      i = i + 1
    end
  end
  return (table.concat(out):gsub(",(%s*[}%]])", "%1"))
end

local function deep_merge(base, override)
  if type(base) ~= "table" or type(override) ~= "table" then
    return override
  end
  local out = {}
  for k, v in pairs(base) do
    out[k] = v
  end
  for k, v in pairs(override) do
    if type(v) == "table" and type(out[k]) == "table" then
      out[k] = deep_merge(out[k], v)
    else
      out[k] = v
    end
  end
  return out
end

local function available_names()
  local ok, prov = pcall(require, "xg.providers")
  local names = (ok and prov.names and prov.names()) or { "claude", "codex", "gemini", "openai" }
  local quoted = {}
  for _, name in ipairs(names) do
    quoted[#quoted + 1] = '"' .. name .. '"'
  end
  return table.concat(quoted, ", ")
end

local function ensure(base)
  local path = M.path()
  vim.fn.mkdir(data_dir(), "p")
  if vim.fn.filereadable(path) == 0 then
    local body = TEMPLATE:gsub("__PROVIDER__", function()
      return vim.json.encode(base.provider or "claude")
    end):gsub("__AVAILABLE__", available_names)
    local fd = io.open(path, "w")
    if fd then
      fd:write(body)
      fd:close()
      pcall(vim.fn.setfperm, path, "rw-------")
    end
  end
  return path
end

function M.load(opts)
  if opts then
    M._opts = opts
  end
  local base = deep_merge(M.defaults(), M._opts or {})
  local path = ensure(base)
  local cfg = base
  local fd = io.open(path, "r")
  if fd then
    local raw = fd:read("*a")
    fd:close()
    local ok, decoded = pcall(vim.json.decode, strip_jsonc(raw))
    if ok and type(decoded) == "table" then
      cfg = deep_merge(base, decoded)
    else
      vim.notify("nvim-XG: failed to parse config (" .. path .. ")", vim.log.levels.WARN)
    end
  end
  M.current = cfg
  return cfg
end

function M.open_float()
  local path = ensure(M.current or M.load())
  local lines = vim.fn.readfile(path)
  if #lines == 0 then
    lines = { "" }
  end

  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(buf, "nvim-XG://config.jsonc")
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].buftype = "acwrite"
  vim.bo[buf].filetype = "jsonc"
  vim.bo[buf].swapfile = false
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].modified = false

  local width = math.min(math.max(60, math.floor(vim.o.columns * 0.6)), vim.o.columns - 4)
  local height = math.min(math.max(10, #lines + 2), vim.o.lines - 6)
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = height,
    row = math.max(1, math.floor((vim.o.lines - height) / 2)),
    col = math.max(1, math.floor((vim.o.columns - width) / 2)),
    style = "minimal",
    border = "rounded",
    title = " XG config · " .. tostring((M.current or {}).provider or "?") .. " · s save · c cancel ",
    title_pos = "center",
  })
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true

  local function close_float()
    pcall(vim.api.nvim_win_close, win, true)
  end

  local function write_config()
    local body = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    vim.fn.writefile(body, path)
    pcall(vim.fn.setfperm, path, "rw-------")
    vim.bo[buf].modified = false
    local parsed = M.load(M._opts)
    vim.notify(
      "nvim-XG: config saved (provider: " .. tostring(parsed.provider) .. ")",
      vim.log.levels.INFO
    )
  end

  local function cancel()
    vim.bo[buf].modified = false
    close_float()
  end

  vim.api.nvim_create_autocmd("BufWriteCmd", {
    buffer = buf,
    callback = write_config,
  })

  vim.keymap.set("n", "s", function()
    write_config()
    close_float()
  end, { buffer = buf, nowait = true, desc = "Save config and reload" })

  vim.keymap.set("n", "c", cancel, { buffer = buf, nowait = true, desc = "Cancel config changes" })
  vim.keymap.set("n", "q", cancel, { buffer = buf, nowait = true, desc = "Cancel config changes" })
  vim.keymap.set("n", "<Esc>", cancel, { buffer = buf, nowait = true, desc = "Cancel config changes" })
end

return M
