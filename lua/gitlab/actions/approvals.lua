local client = require("gitlab.client")
local state = require("gitlab.state")
local u = require("gitlab.utils")

local M = {}

local function change_approval(endpoint)
  local session, id = state.session, state.INFO.id
  client.send_request(endpoint, "POST", nil, function(data)
    if not state.is_current_mr(session, id) then
      return
    end
    u.notify(data.message, vim.log.levels.INFO)
    local summary = require("gitlab.actions.summary")
    summary.refresh_checks()
    state.load_new_state("info", summary.update_summary_details)
  end)
end

M.approve = function()
  change_approval("/mr/approve")
end

M.revoke = function()
  change_approval("/mr/revoke")
end

return M
