-- This module is responsible for rebasing the MR on the Gitlab server and updating the local
-- branch and reviewer state.

local M = {}

---@class RebaseOpts Overrides for the rebase function.
---@field skip_ci? boolean If true, a CI pipeline is not created
---@field force? boolean If true, MR is rebased even if MR already is rebased. This is a client-side concept (not sent to Go server)

local function has_clean_tree()
  local u = require("gitlab.utils")
  -- Check if there are local changes (we wouldn't be able to run `git pull` after rebasing)
  local clean, err = require("gitlab.git").has_clean_tree()
  if not clean then
    u.notify("Cannot rebase when there are changed files", vim.log.levels.ERROR)
    return false
  elseif err ~= nil then
    u.notify("Error while inspecting working tree", vim.log.levels.ERROR)
    return false
  end

  return true
end

local function checks_allow_rebase(checks, force)
  local u = require("gitlab.utils")
  local already_rebased = vim.iter(checks):find(function(check)
    return check.identifier == "NEED_REBASE" and check.status == "SUCCESS"
  end)

  if already_rebased and not force then
    u.notify("MR is already rebased", vim.log.levels.ERROR)
    return false
  end

  local has_conflicts = vim.iter(checks):find(function(check)
    return check.identifier == "CONFLICT" and check.status ~= "SUCCESS" and check.status ~= "INACTIVE"
  end)
  if has_conflicts then
    if has_conflicts.status == "FAILED" then
      u.notify("Rebase locally, resolve all conflicts, then push the branch", vim.log.levels.ERROR)
    else
      u.notify("Check for conflicts hasn't passed successfully", vim.log.levels.WARN)
    end
    return false
  end

  return true
end

---Callback to run after the async `git pull` call exits.
---@param result? string The stdout from the `git pull` call if any
---@param err? string The stderr from the `git pull` call if any
local on_pull_exit = function(result, err)
  if result ~= nil then
    local reviewer = require("gitlab.reviewer")
    if reviewer.tabid ~= nil then
      reviewer.reload()
    end
  elseif err ~= nil then
    require("gitlab.utils").notify(err, vim.log.levels.ERROR)
  end
end

---@class RebaseBody
---@field skip_ci boolean? If true, a CI pipeline is not created.

---Send request to Go server to rebase MR.
---@param rebase_body RebaseBody
local confirm_rebase = function(rebase_body)
  local u = require("gitlab.utils")
  u.notify("Rebase in progress", vim.log.levels.INFO)
  local client = require("gitlab.client")
  client.send_request("/mr/rebase", "POST", rebase_body, function(data)
    u.notify(data.message .. ", updating local state", vim.log.levels.INFO)
    local state = require("gitlab.state")
    require("gitlab.git_async").pull(
      state.settings.connection_settings.remote,
      state.INFO.source_branch,
      on_pull_exit,
      { "--rebase" }
    )
  end)
end

---Rebase the feature branch on the server.
---@param opts RebaseOpts
M.rebase = function(opts)
  opts = opts or {}

  local state = require("gitlab.state")
  local session, id = state.session, state.INFO.id
  state.load_mergeability(function(data)
    if not state.is_current_mr(session, id) then
      return
    end
    if not has_clean_tree() then
      return
    end
    local force = state.settings.rebase_mr.force
    if opts.force ~= nil then
      force = opts.force
    end
    -- Never let a newer display refresh override this operation's veto.
    local checks = data.mergeability_checks
    if not checks_allow_rebase(checks, force) then
      return
    end
    if checks ~= state.MERGEABILITY and not checks_allow_rebase(state.MERGEABILITY, force) then
      return
    end
    local rebase_body = { skip_ci = state.settings.rebase_mr.skip_ci }
    if opts.skip_ci ~= nil then
      rebase_body.skip_ci = opts.skip_ci
    end
    confirm_rebase(rebase_body)
  end)
end

return M
