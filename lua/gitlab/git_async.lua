local M = {}

---Function to run when an async system call finishes.
---Receives the command's stdout as result when successful, or the command's stderr as
---err when unsuccessful.
---@alias OnExitCallback fun(result:string?, err:string?)

---Run a system command asynchronously.
---@param command string[]
---@param on_exit OnExitCallback
---@param cwd? string
local run_system_async = function(command, on_exit, cwd)
  vim.system(command, { text = true, cwd = cwd }, function(result)
    vim.schedule(function()
      if result.code ~= 0 then
        require("gitlab.utils").notify(result.stderr, vim.log.levels.ERROR)
        on_exit(nil, result.stderr)
      else
        on_exit(vim.fn.trim(result.stdout), nil)
      end
    end)
  end)
end

---Pull a branch asynchronously from a remote and execute callback on exit.
---@param remote string The remote to pull from
---@param branch string The branch to pull
---@param on_exit OnExitCallback The callback to execute when the command finishes
---@param args? string[] Extra arguments passed to the `git pull` command
M.pull = function(remote, branch, on_exit, args)
  local current_branch = require("gitlab.git").get_current_branch()
  if not current_branch then
    return
  end
  if current_branch ~= branch then
    on_exit(nil, "Cannot pull. Remote branch is not the same as current branch")
    return
  end
  local cmd = { "git", "pull" }
  vim.list_extend(cmd, args or {})
  vim.list_extend(cmd, { remote, branch })
  run_system_async(cmd, on_exit)
end

---Fetch the remote branch.
---@param remote_branch string The name of the repo and branch to fetch (e.g., "origin/some_branch")
---@param on_exit OnExitCallback
---@param cwd? string
M.fetch_remote_branch = function(remote_branch, on_exit, cwd)
  local remote, branch = string.match(remote_branch, "([^/]+)/(.+)")
  if not remote or not branch then
    on_exit(nil, "Invalid remote branch format: " .. remote_branch)
    return
  end
  run_system_async({ "git", "fetch", remote, branch }, on_exit, cwd)
end

---Function to run on the result of getting the ahead and behind in the get_ahead_behind
---function.
---@alias GetAheadBehindCallback fun(ahead:integer?, behind:integer?, remote_branch:string?)

---Determines the number of commits the current branch is ahead of or behind the remote
---branch and runs on_exit callback with the values.
---@param local_revision? string Branch name or commit SHA
---@param remote_branch? string
---@param on_exit GetAheadBehindCallback
---@param cwd? string
M.get_ahead_behind = function(local_revision, remote_branch, on_exit, cwd)
  if local_revision == nil or remote_branch == nil then
    on_exit(nil, nil, remote_branch)
    return
  end
  cwd = cwd or vim.fn.getcwd()

  ---Callback to run after the async `git fetch` call exits.
  ---@param result? string The stdout from the `git fetch` call if any
  ---@param err? string The stderr from the `git fetch` call if any
  local fetch_remote_branch_callback = function(result, err)
    if result ~= nil then
      local u = require("gitlab.utils")
      run_system_async(
        { "git", "rev-list", "--left-right", "--count", local_revision .. "..." .. remote_branch },
        --- The function to run after the async `git rev-list` call exits.
        ---@param r? string The stdout from the `git rev-list` call if any
        ---@param e? string The stderr from the `git rev-list` call if any
        function(r, e)
          if e ~= nil or r == nil then
            u.notify("Could not determine if branch is up-to-date: " .. (e or "unknown error"), vim.log.levels.ERROR)
            on_exit(nil, nil, remote_branch)
            return
          end
          local ahead, behind = r:match("(%d+)%s+(%d+)")
          if ahead == nil or behind == nil then
            u.notify("Error parsing ahead/behind information", vim.log.levels.ERROR)
            on_exit(nil, nil, remote_branch)
            return
          end
          on_exit(tonumber(ahead), tonumber(behind), remote_branch)
        end,
        cwd
      )
    elseif err ~= nil then
      require("gitlab.utils").notify("Error fetching remote-tracking branch: " .. err, vim.log.levels.ERROR)
      on_exit(nil, nil, remote_branch)
    end
  end

  M.fetch_remote_branch(remote_branch, fetch_remote_branch_callback, cwd)
end

---Check whether a local revision is up-to-date with its remote, without waiting for the fetch.
---@param local_revision? string
---@param remote_branch? string
---@param cwd string
---@param on_exit? fun(up_to_date: boolean)
---@param log_level? vim.log.levels
M.check_revision_up_to_date_on_remote = function(local_revision, remote_branch, cwd, on_exit, log_level)
  local git = require("gitlab.git")
  M.get_ahead_behind(local_revision, remote_branch, function(ahead, behind, upstream)
    require("gitlab.state").ahead_behind = { ahead, behind }
    local up_to_date = git.evaluate_ahead_behind(ahead, behind, upstream, log_level or vim.log.levels.WARN)
    if on_exit then
      on_exit(up_to_date)
    end
  end, cwd)
end

---Check the current branch and report its status.
M.check_current_branch_up_to_date_on_remote = function()
  local git = require("gitlab.git")
  M.check_revision_up_to_date_on_remote(git.get_current_branch(), git.get_remote_branch(), vim.fn.getcwd())
end

return M
