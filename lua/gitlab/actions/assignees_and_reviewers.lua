-- This module is responsible for the assignment of reviewers
-- and assignees in Gitlab, those who must review an MR.

local u = require("gitlab.utils")
local common = require("gitlab.actions.common")
local List = require("gitlab.utils.list")
local state = require("gitlab.state")
local M = {}

M.assign_to_author = function()
  local author = state.INFO.author
  if type(author) ~= "table" or type(author.id) ~= "number" or author.id <= 0 then
    u.notify("Cannot assign MR without a valid author ID.", vim.log.levels.WARN)
    return
  end
  common.metadata_callback("assignee", "replace")(author)
end

M.add_assignee = function()
  M.add_popup("assignee")
end

M.delete_assignee = function()
  M.delete_popup("assignee")
end

M.add_reviewer = function()
  M.add_popup("reviewer")
end

M.delete_reviewer = function()
  M.delete_popup("reviewer")
end

local function select_member(type, add)
  local plural = type .. "s"
  local current = state.INFO[plural]
  local choices = add and M.filter_eligible(state.PROJECT_MEMBERS, current) or current
  vim.ui.select(choices, {
    prompt = "Choose " .. type .. (add and " to add" or " to delete"),
    format_item = function(user)
      return user.username .. " (" .. user.name .. ")"
    end,
  }, common.metadata_callback(type, add and "add" or "remove"))
end

M.add_popup = function(type)
  select_member(type, true)
end

M.delete_popup = function(type)
  select_member(type, false)
end

---@class HasId
---@field id integer The ID of the item

---Return a copy of `current` list of items without items in the `to_remove` list.
---@generic T: HasId
---@generic U: HasId
---@param current T[] Original list of items
---@param to_remove U[] List of items to remove
---@return T[]
M.filter_eligible = function(current, to_remove)
  local ids = u.extract(to_remove, "id")
  return List.new(current):filter(function(member)
    if not u.contains(ids, member.id) then
      return true
    end
  end)
end

return M
