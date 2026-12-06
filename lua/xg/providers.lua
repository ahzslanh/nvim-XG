local M = {}

local registry = {}

function M.register(name, provider)
  registry[name] = provider
end

function M.get(name)
  return registry[name]
end

function M.names()
  local out = {}
  for name in pairs(registry) do
    out[#out + 1] = name
  end
  table.sort(out)
  return out
end

local function run_cli(argv, ctx, on_done)
  vim.system(argv, { text = true, cwd = ctx and ctx.cwd or nil }, function(res)
    vim.schedule(function()
      on_done(res)
    end)
  end)
end

local function cli_provider(build)
  return {
    run = function(prompt, ctx, _cfg, on_done)
      run_cli(build(prompt, ctx), ctx, on_done)
    end,
    edit = function(prompt, ctx, _cfg, on_done)
      run_cli(build(prompt, ctx), ctx, on_done)
    end,
  }
end

M.register("claude", cli_provider(function(prompt)
  return { "claude", "-p", prompt }
end))

M.register("codex", cli_provider(function(prompt)
  return { "codex", "exec", prompt }
end))

M.register("gemini", cli_provider(function(prompt)
  return { "gemini", "-p", prompt }
end))

M.register("openai", {
  run = function(prompt, _ctx, cfg, on_done)
    local pc = (cfg and cfg.providers and cfg.providers.openai) or {}
    local key = (pc.api_key and pc.api_key ~= "") and pc.api_key or os.getenv("OPENAI_API_KEY")
    if not key or key == "" then
      vim.schedule(function()
        on_done({ code = 1, stderr = "API Error: no OpenAI API key. Run :XG config" })
      end)
      return
    end
    local body = vim.json.encode({
      model = pc.model or "gpt-4o-mini",
      messages = { { role = "user", content = prompt } },
    })
    vim.system({
      "curl",
      "-sS",
      "https://api.openai.com/v1/chat/completions",
      "-H",
      "Content-Type: application/json",
      "-H",
      "Authorization: Bearer " .. key,
      "-d",
      body,
    }, { text = true }, function(res)
      vim.schedule(function()
        if res.code ~= 0 then
          local msg = (res.stderr and vim.trim(res.stderr) ~= "") and vim.trim(res.stderr)
            or ("curl exited " .. tostring(res.code))
          on_done({ code = res.code, stderr = "API Error: " .. msg })
          return
        end
        local ok, data = pcall(vim.json.decode, res.stdout or "")
        if ok and type(data) == "table" and data.choices and data.choices[1] then
          local content = (data.choices[1].message and data.choices[1].message.content) or ""
          on_done({ code = 0, stdout = content })
        elseif ok and type(data) == "table" and data.error then
          local em = (type(data.error) == "table" and data.error.message) or tostring(data.error)
          on_done({ code = 1, stderr = "API Error: " .. em })
        else
          on_done({ code = 1, stderr = "API Error: unexpected response: " .. tostring(res.stdout) })
        end
      end)
    end)
  end,
})

return M
