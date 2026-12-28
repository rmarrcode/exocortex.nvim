-- Adapters for headless coding-agent CLIs. Each adapter builds an argv for a
-- prompt and extracts the final response text from captured stdout. Extra
-- adapters (or overrides) can be merged in via require("exocortex").setup().

local M = {}

local LIMIT_PATTERNS = {
  "usage limit",
  "rate limit",
  "quota",
  "credit balance is too low",
  "too many requests",
  "try again later",
}

local AUTH_PATTERNS = {
  "authentication_failed",
  "authentication failed",
  "unauthenticated",
  "not logged in",
}

local claude_auth_cache = {
  checked_at = 0,
  logged_in = false,
}

local function collect_json_text(raw)
  local texts = {}

  for line in (raw or ""):gmatch("[^\n]+") do
    local ok, event = pcall(vim.json.decode, line)
    if ok and type(event) == "table" then
      if type(event.error) == "string" and vim.trim(event.error) ~= "" then
        texts[#texts + 1] = event.error
      end

      if type(event.message) == "string" and vim.trim(event.message) ~= "" then
        texts[#texts + 1] = event.message
      end

      if type(event.result) == "string" and vim.trim(event.result) ~= "" then
        texts[#texts + 1] = event.result
      end
    end
  end

  return texts
end

local function classify_limit_error(text)
  local lowered = (text or ""):lower()

  for _, pattern in ipairs(LIMIT_PATTERNS) do
    if lowered:find(pattern, 1, true) then
      return true
    end
  end

  return false
end

local function classify_auth_error(text)
  local lowered = (text or ""):lower()

  for _, pattern in ipairs(AUTH_PATTERNS) do
    if lowered:find(pattern, 1, true) then
      return true
    end
  end

  return false
end

local function claude_logged_in()
  if vim.fn.executable("claude") ~= 1 then
    return false
  end

  local now = vim.uv.now()
  if claude_auth_cache.checked_at ~= 0 and now - claude_auth_cache.checked_at < 15000 then
    return claude_auth_cache.logged_in
  end

  local result = vim.system({ "claude", "auth", "status" }, { text = true }):wait()
  local stdout = result.stdout or ""
  local logged_in = false

  if stdout ~= "" then
    local ok, data = pcall(vim.json.decode, stdout)
    if ok and type(data) == "table" then
      logged_in = data.loggedIn == true
    else
      logged_in = stdout:find([["loggedIn"%s*:%s*true]]) ~= nil
    end
  end

  claude_auth_cache.checked_at = now
  claude_auth_cache.logged_in = logged_in
  return logged_in
end

local function format_run_error(name, code, stdout, stderr)
  local parts = {}

  for _, text in ipairs(collect_json_text(stderr)) do
    parts[#parts + 1] = text
  end
  for _, text in ipairs(collect_json_text(stdout)) do
    parts[#parts + 1] = text
  end

  local fallback = vim.trim(stderr ~= "" and stderr or (stdout or ""))
  if fallback ~= "" then
    parts[#parts + 1] = fallback
  end

  local detail
  for _, text in ipairs(parts) do
    local trimmed = vim.trim(text)
    if trimmed ~= "" and not trimmed:match("\"subtype\"%s*:%s*\"init\"") then
      detail = trimmed
      break
    end
  end

  if not detail or detail == "" then
    detail = "the agent exited before producing a usable response"
  end

  detail = detail:gsub("%s+", " ")

  if classify_limit_error(detail) then
    return string.format(
      "%s hit a usage limit and stopped. Wait for the provider limit to reset or switch agents. %s",
      name,
      detail
    )
  end

  if classify_auth_error(detail) then
    return string.format(
      "%s is not authenticated. Run `claude auth login` or switch agents. %s",
      name,
      detail
    )
  end

  return string.format("%s exited with %d: %s", name, code, detail)
end

local function command_spec(args, stdin)
  return { args = args, stdin = stdin }
end

local function normalize_command_spec(spec)
  if type(spec) == "table" and type(spec.args) == "table" then
    return spec.args, spec.stdin
  end

  return spec, nil
end

local function normalize_codex_model(model)
  if not model or model == "" then
    return nil
  end

  local model_id = model:match("^([^|]+)")
  model_id = model_id:gsub("^codex/", "")

  -- Session state can outlive a Codex CLI update. Ignore stale selections so
  -- old sessions fall back to the currently configured Codex default.
  local output = vim.fn.system({ "codex", "debug", "models" })
  if vim.v.shell_error ~= 0 then
    return nil
  end
  local ok, catalog = pcall(vim.json.decode, output)
  if not ok or type(catalog) ~= "table" or type(catalog.models) ~= "table" then
    return nil
  end
  for _, entry in ipairs(catalog.models) do
    if entry.visibility == "list" and entry.slug == model_id then
      return model_id
    end
  end
  return nil
end

M.adapters = {
  claude = {
    exe = "claude",
    env = { CLAUDE_CODE_SUBPROCESS_ENV_SCRUB = "0" },
    cmd = function(prompt, model)
      local args = {
        "claude",
        "--output-format", "stream-json",
        "--verbose",
        "--permission-mode", "bypassPermissions",
      }
      if model and model ~= "" then
        table.insert(args, "--model")
        table.insert(args, model)
      end
      table.insert(args, "-p")
      table.insert(args, "--input-format")
      table.insert(args, "text")
      return command_spec(args, prompt)
    end,
    parse = function(stdout)
      local texts = {}

      for line in stdout:gmatch("[^\n]+") do
        local ok, event = pcall(vim.json.decode, line)

        if ok and type(event) == "table" then
          if event.type == "result" and type(event.result) == "string" then
            return event.result
          end

          if event.type == "assistant" and event.message and type(event.message.content) == "table" then
            for _, part in ipairs(event.message.content) do
              if part.type == "text" and part.text then
                table.insert(texts, part.text)
              end
            end
          end
        end
      end

      return table.concat(texts, "\n\n")
    end,
  },

  codex = {
    exe = "codex",
    cmd = function(prompt, model)
      local model_id = normalize_codex_model(model)
      local args = {
        "codex",
        "exec",
        "--json",
        "--sandbox",
        "danger-full-access",
      }
      if model_id and model_id ~= "" then
        table.insert(args, "--model")
        table.insert(args, model_id)
      end
      -- Codex exec does not accept a reasoning-effort flag; session UIs may
      -- still encode one, but we deliberately ignore it here.
      table.insert(args, "-")
      return command_spec(args, prompt)
    end,
    parse = function(stdout)
      local last

      for line in stdout:gmatch("[^\n]+") do
        local ok, event = pcall(vim.json.decode, line)

        if ok and type(event) == "table" then
          local item = event.item or event.msg or event

          if type(item) == "table" and item.text and item.type == "agent_message" then
            last = item.text
          end
        end
      end

      return last or vim.trim(stdout)
    end,
  },

  antigravity = {
    exe = "agy",
    cmd = function(prompt, model)
      local model_id, effort
      if model and model ~= "" then
        model_id, effort = model:match("^([^|]+)|?(.*)$")
        if effort == "" then effort = nil end
      end
      local args = {
        "agy",
        "--dangerously-skip-permissions",
      }
      if model_id and model_id ~= "" then
        table.insert(args, "--model")
        table.insert(args, model_id)
      end
      if effort then
        table.insert(args, "--reasoning-effort")
        table.insert(args, effort)
      end
      table.insert(args, "--print")
      table.insert(args, prompt)
      return args
    end,
    parse = function(stdout)
      return vim.trim(stdout)
    end,
  },

  -- Leave model selection to Aider's own configuration.
  aider = {
    exe = "aider",
    model = nil,
    cmd = function(prompt, model)
      local args = {
        "aider",
        "--yes",
        "--no-auto-commits",
        "--no-pretty",
      }
      local active_model = (model and model ~= "") and model or M.adapters.aider.model
      if active_model and active_model ~= "" then
        table.insert(args, "--model")
        table.insert(args, active_model)
      end
      table.insert(args, "--message")
      table.insert(args, prompt)
      return args
    end,
    parse = function(stdout)
      return vim.trim(stdout)
    end,
  },
}

function M.available()
  local names = {}

  for name, adapter in pairs(M.adapters) do
    if vim.fn.executable(adapter.exe) == 1 and (name ~= "claude" or claude_logged_in()) then
      table.insert(names, name)
    end
  end

  table.sort(names)
  return names
end

function M.run(name, model, prompt, cwd, on_done)
  local adapter = M.adapters[name]

  if not adapter then
    on_done(nil, "unknown agent: " .. name)
    return
  end

  if name == "claude" and not claude_logged_in() then
    on_done(nil, "claude is not authenticated. Run `claude auth login` first.")
    return
  end

  local args, stdin = normalize_command_spec(adapter.cmd(prompt, model))
  vim.system(args, { text = true, cwd = cwd, env = adapter.env, stdin = stdin }, function(result)
    vim.schedule(function()
      if result.code ~= 0 then
        local err = format_run_error(name, result.code, result.stdout or "", result.stderr or "")
        on_done(nil, err:sub(1, 500))
        return
      end

      local response = adapter.parse(result.stdout or "")

      if response == "" then
        response = "(empty response)"
      end

      on_done(response)
    end)
  end)
end

return M
