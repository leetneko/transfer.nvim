local M = {}

-- run a git command in the given directory
-- @param args table
-- @param cwd string|nil
-- @param callback function called with (code, stdout_lines, stderr_string)
-- @return void
local function git(args, cwd, callback)
  -- --literal-pathspecs: a file named "a*.txt" is a path, not a glob
  local cmd = { "git", "--literal-pathspecs" }
  vim.list_extend(cmd, args)
  local stdout = {}
  local stderr = {}
  local job = vim.fn.jobstart(cmd, {
    cwd = cwd,
    stdout_buffered = true,
    stderr_buffered = true,
    on_stdout = function(_, data, _)
      if data then
        vim.list_extend(stdout, data)
      end
    end,
    on_stderr = function(_, data, _)
      if data then
        vim.list_extend(stderr, data)
      end
    end,
    on_exit = function(_, code, _)
      -- drop trailing empty lines produced by the buffered output
      while #stdout > 0 and stdout[#stdout] == "" do
        table.remove(stdout)
      end
      callback(code, stdout, vim.trim(table.concat(stderr, "\n")))
    end,
  })
  if job <= 0 then
    -- git missing or not executable: on_exit never fires
    callback(-1, {}, "Could not run: " .. table.concat(cmd, " "))
  end
end

-- how many commits are offered when no sha is given
local PICKER_LIMIT = 50

-- let the user pick a commit from the recent history
-- vim.ui.select is used, so any configured picker (snacks, fzf-lua, telescope,
-- dressing) shows the list with its own fuzzy search
-- @param callback function called with the chosen sha, not called on cancel
-- @return void
function M.pick_commit(callback)
  git({ "log", "--oneline", "-n", tostring(PICKER_LIMIT) }, vim.loop.cwd(), function(code, stdout, stderr)
    if code ~= 0 or #stdout == 0 then
      vim.notify(stderr ~= "" and stderr or "No commits found", vim.log.levels.ERROR, {
        title = "Transfer.nvim",
        icon = " ",
      })
      return
    end
    vim.ui.select(stdout, { prompt = "Deploy commit:" }, function(choice)
      if choice == nil then
        return
      end
      callback(choice:match("^%S+"))
    end)
  end)
end

local UNESCAPE = {
  a = "\a",
  b = "\b",
  f = "\f",
  n = "\n",
  r = "\r",
  t = "\t",
  v = "\v",
  ["\\"] = "\\",
  ['"'] = '"',
}

-- undo the C style quoting git applies to paths holding control characters,
-- quotes, backslashes or non ASCII bytes
-- `-z` would avoid the quoting, but jobstart reports a NUL separator and a
-- newline inside a file name identically, which shifts the whole stream
-- @param path string
-- @return string
function M.unquote_path(path)
  if path:sub(1, 1) ~= '"' then
    return path
  end

  local body = path:sub(2, -2)
  local out = {}
  local idx = 1
  while idx <= #body do
    local char = body:sub(idx, idx)
    if char ~= "\\" then
      table.insert(out, char)
      idx = idx + 1
    else
      local octal = body:match("^%d%d%d", idx + 1)
      if octal then
        table.insert(out, string.char(tonumber(octal, 8)))
        idx = idx + 4
      else
        local escaped = body:sub(idx + 1, idx + 1)
        table.insert(out, UNESCAPE[escaped] or escaped)
        idx = idx + 2
      end
    end
  end
  return table.concat(out)
end

-- parse `git diff-tree --name-status` output
-- a quoted path never spans lines, so one line is always one change
-- @param lines table
-- @return table list of { status = string, path = string, old_path = string|nil }
function M.parse_name_status(lines)
  local changes = {}
  for _, line in ipairs(lines) do
    if line ~= "" then
      local parts = vim.split(line, "\t")
      -- statuses can carry a similarity score, e.g. "R096"
      local status = parts[1]:sub(1, 1)
      if (status == "R" or status == "C") and parts[3] then
        table.insert(changes, {
          status = status,
          path = M.unquote_path(parts[3]),
          old_path = M.unquote_path(parts[2]),
        })
      elseif parts[2] then
        table.insert(changes, { status = status, path = M.unquote_path(parts[2]) })
      end
    end
  end
  return changes
end

-- identify a deployment for password reuse
-- the same host can be deployed to under different accounts
-- @param deployment table
-- @return string
function M.deployment_key(deployment)
  return (deployment.username or "") .. "@" .. deployment.host
end

-- every local path a change touches, deduplicated
-- @param changes table
-- @return table
function M.changed_paths(changes)
  local paths = {}
  for _, change in ipairs(changes) do
    if not vim.tbl_contains(paths, change.path) then
      table.insert(paths, change.path)
    end
    if change.old_path and not vim.tbl_contains(paths, change.old_path) then
      table.insert(paths, change.old_path)
    end
  end
  return paths
end

-- turn parsed changes into remote actions
-- A / M upload, D delete, R upload the new path and delete the old one,
-- C uploads the new path only.
-- @param changes table
-- @param root string repository root
-- @return table actions, table unmapped, table excluded, boolean no_config
function M.plan(changes, root)
  local transfer = require("transfer.transfer")
  local actions = {}
  local unmapped = {}
  local excluded = {}
  local no_config = false

  -- the deployment config and every mapping are relative to the cwd, so a file
  -- living above it can't be mapped. Without this it would be uploaded to the
  -- mapped remote joined with its local absolute path.
  local cwd = vim.loop.cwd()

  local function add(kind, rel)
    local path = root .. "/" .. rel
    if path:sub(1, #cwd + 1) ~= cwd .. "/" then
      table.insert(unmapped, rel)
      return
    end
    local remote_path, deployment, reason = transfer.remote_scp_path(path, true)
    if remote_path == nil then
      if reason == "no_config" then
        no_config = true
      elseif reason == "excluded" then
        table.insert(excluded, rel)
      else
        table.insert(unmapped, rel)
      end
      return
    end
    table.insert(actions, { kind = kind, path = path, rel = rel, remote = remote_path, deployment = deployment })
  end

  for _, change in ipairs(changes) do
    if change.status == "D" then
      add("delete", change.path)
    else
      add("upload", change.path)
      if change.status == "R" then
        add("delete", change.old_path)
      end
    end
  end

  -- a rename can resolve to the remote path of its own upload: a case only
  -- rename landing on a case insensitive remote, or two mappings sharing a
  -- remote directory. Deleting it would remove the file just uploaded.
  local uploaded = {}
  for _, action in ipairs(actions) do
    if action.kind == "upload" then
      uploaded[action.remote] = true
    end
  end
  local kept = {}
  for _, action in ipairs(actions) do
    if not (action.kind == "delete" and uploaded[action.remote]) then
      table.insert(kept, action)
    end
  end

  return kept, unmapped, excluded, no_config
end

-- show the given entries in the quickfix, so long lists stay readable
-- @param title string
-- @param items table
-- @return void
local function show_qflist(title, items)
  vim.fn.setqflist({}, "r", { title = title, items = items })
  vim.api.nvim_command("copen")
end

-- quickfix items for the planned actions
-- @param actions table
-- @param excluded table
-- @param root string
-- @return table
function M.qf_items(actions, excluded, root)
  local items = {}
  for _, action in ipairs(actions) do
    table.insert(items, {
      filename = action.path,
      lnum = 1,
      text = action.kind .. "  ->  " .. action.remote,
    })
  end
  for _, rel in ipairs(excluded) do
    table.insert(items, {
      filename = root .. "/" .. rel,
      lnum = 1,
      text = "skip  (excluded from deployment)",
    })
  end
  return items
end

-- ask once per host for the deployments configured with `password = true`,
-- instead of once per transferred file
-- the passwords are kept in memory only for the duration of this deployment
-- @param actions table
-- @param callback function called with a table of host -> password,
--        not called when the user cancels a prompt
-- @return void
local function prompt_passwords(actions, callback)
  local transfer = require("transfer.transfer")
  local hosts = {}
  local seen = {}
  for _, action in ipairs(actions) do
    local deployment = action.deployment
    local key = M.deployment_key(deployment)
    if deployment.password == true and not seen[key] then
      seen[key] = true
      table.insert(hosts, deployment)
    end
  end

  local passwords = {}
  local function step(idx)
    local deployment = hosts[idx]
    if deployment == nil then
      callback(passwords)
      return
    end
    transfer.prompt_password(deployment, function(input)
      if input == false then
        -- prompt_password already said why, just clear the plan away
        vim.api.nvim_command("cclose")
        return
      end
      passwords[M.deployment_key(deployment)] = input
      step(idx + 1)
    end)
  end

  step(1)
end

-- the remote directories the uploads need, grouped per deployment
-- @param actions table
-- @return table list of { key = string, deployment = table, dirs = table }
function M.remote_dirs(actions)
  local transfer = require("transfer.transfer")
  local groups = {}
  local order = {}

  for _, action in ipairs(actions) do
    if action.kind == "upload" then
      local _, remote_file = transfer.split_scp_path(action.remote)
      -- no slash means the file sits in the home dir, which always exists
      local dir = remote_file and remote_file:match("^(.+)/[^/]+$")
      if dir then
        local key = M.deployment_key(action.deployment)
        local group = groups[key]
        if group == nil then
          group = { key = key, deployment = action.deployment, dirs = {}, seen = {} }
          groups[key] = group
          table.insert(order, group)
        end
        if not group.seen[dir] then
          group.seen[dir] = true
          table.insert(group.dirs, dir)
        end
      end
    end
  end

  return order
end

-- create the directories the uploads need, one ssh call per deployment
-- a failure is reported but does not stop the deployment: the uploads that
-- do not need the missing directory should still run
-- @param actions table
-- @param passwords table
-- @param callback function
-- @return void
local function ensure_remote_dirs(actions, passwords, callback)
  local transfer = require("transfer.transfer")
  local groups = M.remote_dirs(actions)

  local function step(idx)
    local group = groups[idx]
    if group == nil then
      callback()
      return
    end
    transfer.make_remote_dirs(group.deployment, group.dirs, function()
      step(idx + 1)
    end, passwords[group.key])
  end

  step(1)
end

-- run the actions one after another and report the result
-- sequential on purpose: parallel transfers would open one connection per file
-- and interleave the notifications of every file
-- @param actions table
-- @param sha string
-- @param passwords table host -> password
-- @return void
local function run(actions, sha, passwords)
  local transfer = require("transfer.transfer")
  local failed = {}

  local function report()
    if #failed == 0 then
      vim.notify(#actions .. " file(s) deployed", vim.log.levels.INFO, {
        title = "Deployed " .. sha,
        icon = "",
        timeout = 4000,
      })
      return
    end
    vim.notify(#failed .. " of " .. #actions .. " file(s) failed, see the quickfix", vim.log.levels.ERROR, {
      title = "Deployed " .. sha .. " with errors",
      icon = " ",
      timeout = 8000,
    })
    show_qflist("Failed to deploy " .. sha, failed)
  end

  local function step(idx)
    local action = actions[idx]
    if action == nil then
      report()
      return
    end

    local function done(ok)
      if not ok then
        table.insert(failed, { filename = action.path, lnum = 1, text = "failed to " .. action.kind })
      end
      step(idx + 1)
    end

    local password = passwords[M.deployment_key(action.deployment)]
    if action.kind == "upload" then
      transfer.upload_file(action.path, done, password)
    else
      transfer.delete_file(action.path, done, password)
    end
  end

  step(1)
end

-- deploy the changes of a single commit
-- @param sha string|nil defaults to HEAD
-- @return void
function M.deploy(sha)
  if sha == nil or sha == "" then
    sha = "HEAD"
  end

  git({ "rev-parse", "--show-toplevel" }, vim.loop.cwd(), function(code, stdout, stderr)
    if code ~= 0 or stdout[1] == nil then
      vim.notify(stderr ~= "" and stderr or "Not a git repository", vim.log.levels.ERROR, {
        title = "Transfer.nvim",
        icon = " ",
      })
      return
    end
    local root = stdout[1]

    -- -M so renames arrive as R instead of a D/A pair,
    -- --root so the first commit of a repo lists its files instead of nothing,
    -- -- so a sha can't be read as an option
    local args = { "diff-tree", "--root", "--no-commit-id", "--name-status", "-r", "-M", sha, "--" }
    git(args, root, function(dt_code, dt_out, dt_err)
      if dt_code ~= 0 then
        vim.notify(dt_err ~= "" and dt_err or ("Unknown commit: " .. sha), vim.log.levels.ERROR, {
          title = "Transfer.nvim",
          icon = " ",
        })
        return
      end

      local changes = M.parse_name_status(dt_out)
      if #changes == 0 then
        vim.notify("No changed files in " .. sha, vim.log.levels.WARN, {
          title = "Transfer.nvim",
          icon = "",
        })
        return
      end

      -- the working tree is uploaded, so it has to match the commit
      local diff_args = { "diff", "--name-only", sha, "--" }
      vim.list_extend(diff_args, M.changed_paths(changes))
      git(diff_args, root, function(diff_code, diff_out, diff_err)
        -- never treat a failed check as a clean working tree
        if diff_code ~= 0 then
          vim.notify(
            "Could not check the working tree against " .. sha .. "\n" .. diff_err,
            vim.log.levels.ERROR,
            { title = "Transfer.nvim", icon = " ", timeout = 8000 }
          )
          return
        end

        local dirty = {}
        for _, path in ipairs(diff_out) do
          if path ~= "" then
            table.insert(dirty, M.unquote_path(path))
          end
        end
        if #dirty > 0 then
          vim.notify(
            "Working tree differs from " .. sha .. ":\n" .. table.concat(dirty, "\n"),
            vim.log.levels.ERROR,
            { title = "Transfer.nvim", icon = " ", timeout = 8000 }
          )
          return
        end

        local actions, unmapped, excluded, no_config = M.plan(changes, root)
        if no_config then
          vim.notify(
            "No deployment config found in\n" .. vim.loop.cwd() .. "/.nvim/deployment.lua"
              .. "\n\nRun `:TransferInit` to create it",
            vim.log.levels.ERROR,
            { title = "Transfer.nvim", icon = " ", timeout = 8000 }
          )
          return
        end
        if #unmapped > 0 then
          vim.notify(
            "Not mapped in deployment config:\n" .. table.concat(unmapped, "\n"),
            vim.log.levels.ERROR,
            { title = "Transfer.nvim", icon = " ", timeout = 8000 }
          )
          return
        end
        if #actions == 0 then
          vim.notify("All changed files are excluded from deployment", vim.log.levels.WARN, {
            title = "Transfer.nvim",
            icon = "",
          })
          return
        end

        show_qflist("Deploy " .. sha, M.qf_items(actions, excluded, root))
        local prompt = "Deploy " .. #actions .. " change(s) of " .. sha .. "?"
        vim.ui.select({ "Deploy", "Cancel" }, { prompt = prompt }, function(choice)
          if choice ~= "Deploy" then
            vim.api.nvim_command("cclose")
            return
          end
          prompt_passwords(actions, function(passwords)
            ensure_remote_dirs(actions, passwords, function()
              run(actions, sha, passwords)
            end)
          end)
        end)
      end)
    end)
  end)
end

return M
