local M = {}

-- ssh options that take a value and may appear in the [cloud] `ssh` setting.
local VALUE_FLAGS = { ["-p"] = true, ["-i"] = true, ["-L"] = true, ["-l"] = true }

-- Turn an ssh command as Vast.ai shows it ("ssh -p 50983 root@1.2.3.4") into an
-- argv list. Returns nil and a message when it isn't one.
function M.parse(command)
  if type(command) ~= "string" or vim.trim(command) == "" then
    return nil, "no ssh command set; add `ssh = ssh -p PORT root@IP` under [cloud]"
  end

  local words = vim.split(vim.trim(command), "%s+")
  if words[1] == "ssh" then
    table.remove(words, 1)
  end

  -- accept-new: every rented instance is a new host, so don't stop to ask about
  -- it; a known host whose key changed is still refused.
  local argv, host = { "ssh", "-o", "ServerAliveInterval=30", "-o", "ConnectTimeout=15",
    "-o", "StrictHostKeyChecking=accept-new", "-o", "LogLevel=ERROR" }, nil
  local i = 1
  while i <= #words do
    local word = words[i]
    if VALUE_FLAGS[word] then
      local value = words[i + 1]
      if not value then
        return nil, word .. " needs a value in [cloud] ssh"
      end
      if word == "-p" and not (value:match("^%d+$") and tonumber(value) >= 1 and tonumber(value) <= 65535) then
        return nil, "invalid port in [cloud] ssh: " .. value
      end
      if word == "-i" then
        value = vim.fn.expand(value)
      end
      vim.list_extend(argv, { word, value })
      i = i + 2
    elseif word:sub(1, 1) == "-" then
      return nil, "unsupported option in [cloud] ssh: " .. word
    elseif host then
      return nil, "unexpected text in [cloud] ssh: " .. word
    else
      host = word
      i = i + 1
    end
  end

  if not host then
    return nil, "[cloud] ssh has no host, e.g. ssh -p 50983 root@1.2.3.4"
  end
  table.insert(argv, host)
  return argv
end

-- `cfg` is the project's parsed config.exocortex; its [cloud] section holds
-- `ssh` and optionally `remote_dir`.
function M.settings(cfg)
  if not cfg._path then
    return nil, "no config.exocortex found; create one in the project root with:\n[cloud]\nssh = ssh -p PORT root@IP"
  end
  local cloud = cfg.cloud or {}
  local argv, err = M.parse(cloud.ssh)
  if not argv then
    return nil, err .. " (" .. vim.fn.fnamemodify(cfg._path, ":~") .. ")"
  end
  return { argv = argv, remote_dir = (cloud.remote_dir or "/workspace"):gsub("/+$", "") }
end

local function executable(path)
  return path and vim.fn.executable(path) == 1
end

-- The project to mirror: the git root above `start`, its venv, and where both
-- live on the host. Returns nil when `start` isn't in a git repository.
function M.project(start, configured_python, remote_dir)
  local root = vim.fs.root(start, ".git")
  if not root then
    return nil
  end

  local python = executable(configured_python) and configured_python or nil
  local parent = vim.fs.dirname(root)
  for _, dir in ipairs({ root .. "/.venv", root .. "/venv", parent .. "/.venv", parent .. "/venv" }) do
    if not python and executable(dir .. "/bin/python") then
      python = dir .. "/bin/python"
    end
  end

  local name = vim.fs.basename(root)
  local base = remote_dir .. "/" .. name .. "_env"
  return {
    root = root,
    python = python,
    remote_base = base,
    remote_root = base .. "/" .. name,
    remote_python = base .. "/.venv/bin/python",
  }
end

function M.setup_command(settings, project, mode)
  local script = vim.api.nvim_get_runtime_file("lua/exocortex/cloud_setup.sh", false)[1]
  local argv = { "bash", script, project.root, project.python or "-", project.remote_base, mode }
  return vim.list_extend(argv, vim.list_slice(settings.argv, 2))
end

-- Rewrite local project paths inside `value` to their place on the host.
function M.to_remote(project, value)
  local from = 1
  local out = {}
  while true do
    local s, e = value:find(project.root, from, true)
    if not s then
      return table.concat(out) .. value:sub(from)
    end
    local boundary = value:sub(e + 1, e + 1):match("^[%w_.-]$") == nil
    table.insert(out, value:sub(from, s - 1) .. (boundary and project.remote_root or project.root))
    from = e + 1
  end
end

-- debugpy's adapter runs on the host and talks DAP over ssh's stdin/stdout, so
-- no port has to be opened or forwarded.
function M.adapter(settings, project, remote_cwd)
  local args, i = { "-T", "-o", "BatchMode=yes" }, 2
  while i <= #settings.argv do
    if settings.argv[i] == "-L" then
      i = i + 2
    else
      table.insert(args, settings.argv[i])
      i = i + 1
    end
  end
  local quote = function(s)
    return "'" .. s:gsub("'", "'\\''") .. "'"
  end
  table.insert(args, "mkdir -p " .. quote(remote_cwd) .. " && exec " .. quote(project.remote_python) .. " -m debugpy.adapter")
  return { type = "executable", command = "ssh", args = args, options = { initialize_timeout_sec = 120 } }
end

-- `launch` holds local paths: name, cwd, program or module, args, env.
function M.launch_config(project, launch)
  local function map(list)
    return list and vim.tbl_map(function(v)
      return M.to_remote(project, v)
    end, list) or nil
  end
  return {
    type = "python_cloud",
    request = "launch",
    name = launch.name .. " (cloud)",
    cwd = M.to_remote(project, launch.cwd),
    program = launch.program and M.to_remote(project, launch.program) or nil,
    module = launch.module,
    args = map(launch.args),
    env = map(launch.env),
    python = { project.remote_python },
    pathMappings = { { localRoot = project.root, remoteRoot = project.remote_root } },
    justMyCode = false,
    subProcess = false,
    -- integratedTerminal would start the program on this machine.
    console = "internalConsole",
  }
end

-- Switch this window to the nvim that cloud_setup.sh left running on the host.
-- Everything after that (files, terminals, debugging) happens there. This nvim
-- waits in the background for :CloudLeave, and quits if the window is closed.
function M.connect(settings, remote_sock)
  local sock = vim.fn.tempname()
  local args, host = { "ssh", "-N", "-o", "BatchMode=yes", "-L", sock .. ":" .. remote_sock }, settings.argv[#settings.argv]
  vim.list_extend(args, vim.list_slice(settings.argv, 2))
  local tunnel_error = {}
  local tunnel = vim.fn.jobstart(args, {
    on_stderr = function(_, lines)
      vim.list_extend(tunnel_error, lines)
    end,
  })
  local timer, chan, tries = vim.uv.new_timer(), nil, 0

  local function close()
    if not timer:is_closing() then
      timer:stop()
      timer:close()
    end
    if chan then
      pcall(vim.fn.chanclose, chan)
    end
    pcall(vim.fn.jobstop, tunnel)
  end

  local unattended = 0
  local function watch()
    if #vim.api.nvim_list_uis() > 0 then
      return
    end
    local ok, uis = pcall(vim.rpcrequest, chan, "nvim_list_uis")
    unattended = (ok and #uis > 0) and 0 or unattended + 1
    if unattended >= 2 then -- the window was closed, or the other nvim is gone
      close()
      vim.cmd("qa!") -- :cloud made sure that nothing here is unsaved
    end
  end

  timer:start(100, 200, vim.schedule_wrap(function()
    if chan or timer:is_closing() then
      return
    end
    tries = tries + 1
    local ok, id = pcall(vim.fn.sockconnect, "pipe", sock, { rpc = true })
    if ok and id > 0 and pcall(vim.rpcrequest, id, "nvim_set_var", "exocortex_cloud_local", vim.v.servername) then
      chan = id
      timer:stop()
      timer:start(3000, 3000, vim.schedule_wrap(watch))
      vim.api.nvim_create_autocmd("UIEnter", {
        once = true,
        callback = function()
          close()
          vim.notify("Cloud: back on this computer; nvim on " .. host .. " keeps running", vim.log.levels.INFO)
        end,
      })
      vim.cmd("stopinsert")
      vim.cmd("connect " .. vim.fn.fnameescape(sock))
    elseif tries > 75 then
      close()
      vim.notify("Cloud: could not reach nvim on " .. host .. "\n" .. table.concat(tunnel_error, "\n"), vim.log.levels.ERROR)
    end
  end))
end

return M
