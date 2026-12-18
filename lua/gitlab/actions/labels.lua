-- This module is responsible for the creation, deletion,
-- and assignment and removeal of labels.
local u = require("gitlab.utils")
local common = require("gitlab.actions.common")
local state = require("gitlab.state")
local List = require("gitlab.utils.list")

local M = {}

M.add_label = function()
  M.add_popup()
end

M.delete_label = function()
  M.delete_popup()
end

---Return a list of all label names available in this project.
---@return List<string>
local get_all_labels = function()
  return List.new(state.LABELS):map(function(label)
    return label.Name
  end)
end

M.add_popup = function()
  local unused_labels = u.difference(get_all_labels(), state.INFO.labels)
  vim.ui.select(unused_labels, { prompt = "Choose label to add" }, common.metadata_callback("label", "add"))
end

M.delete_popup = function()
  vim.ui.select(state.INFO.labels, { prompt = "Choose label to delete" }, common.metadata_callback("label", "remove"))
end

return M
