-- This module is responsible for the MR description
-- This lets the user open the description in a popup and
-- send edits to the description back to Gitlab

local Layout = require("nui.layout")
local Popup = require("nui.popup")
local async = require("gitlab.async")
local git = require("gitlab.git")
local client = require("gitlab.client")
local common = require("gitlab.actions.common")
local u = require("gitlab.utils")
local popup = require("gitlab.popup")
local state = require("gitlab.state")
local miscellaneous = require("gitlab.actions.miscellaneous")

-- No-break space used in summary details to make matching different parts of the line more robust.
local nbsp = " "

local M = {
  layout_visible = false,
  layout = nil,
  layout_buf = nil,
  title_bufnr = nil,
  description_bufnr = nil,
}

-- Never replace an edit made while the cached summary was on screen.
local function refresh_field(buf, original, updated)
  if vim.deep_equal(original, updated) then
    return true
  end
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  if not vim.deep_equal(lines, original) then
    return vim.deep_equal(lines, updated)
  end
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, updated)
  return true
end

-- Both opening the summary and changing approval can start a new checks request.
M.refresh_checks = function()
  local session, id = state.session, state.INFO.id
  if M.checks_status ~= "Loading…" then
    M.checks_status = "Loading…"
    M.update_summary_details()
  end
  local function current()
    return state.is_current_mr(session, id)
  end
  state.load_mergeability(function()
    M.checks_status = nil
    M.update_summary_details()
  end, function(err)
    M.checks_status = "Unavailable"
    M.update_summary_details()
    client.notify_error(err)
  end, current)
end

-- A draft can stay visible while the user switches to a different MR.
local owner

local function current_layout(layout)
  return M.layout_visible
    and M.layout == layout
    and state.is_current_mr(owner.session, owner.id)
    and vim.api.nvim_buf_is_valid(M.description_bufnr)
    and vim.api.nvim_buf_is_valid(M.title_bufnr)
end

local function close(layout)
  if not M.layout_visible or M.layout ~= layout then
    return
  end
  M.layout_visible = false
  local session, id = owner.session, owner.id
  owner = nil
  local pending = session.unverified_info
  if pending and pending.id == id then
    -- A read already in flight belongs to the period before this popup closed.
    pending.closed_after = session.info_requested or 0
  end
  layout:unmount()
end

local function open(cached)
  local session, id = state.session, state.INFO.id
  local title, description = state.INFO.title, state.INFO.description
  local description_lines = common.build_content(description)
  local verified = not cached and not session.saving
  local refresh_error
  session.unverified_info = not verified and { id = id } or nil

  require("gitlab.git_async").check_current_branch_up_to_date_on_remote()

  M.checks_status = "Loading…"
  local info_lines = state.settings.info.enabled and M.build_info_lines() or { "" }

  local layout, title_popup, description_popup, info_popup = M.create_layout(info_lines)

  layout:mount()

  local popups = {
    title_popup,
    description_popup,
    info_popup,
  }

  M.layout = layout
  owner = { session = session, id = id }
  M.info_popup = info_popup
  M.title_popup = title_popup
  M.description_popup = description_popup
  M.layout_buf = layout.bufnr
  M.layout_visible = true

  local function exit()
    close(layout)
  end

  local function current()
    return current_layout(layout)
  end

  local function submit()
    -- Approval can replace INFO for the same MR. Only the two submitted fields must still match.
    if not current() or not verified or session.info_conflict then
      u.notify(
        refresh_error or "MR summary not verified. Wait for refresh or reopen before saving.",
        vim.log.levels.WARN
      )
      return false
    end
    if state.INFO.title ~= title or state.INFO.description ~= description then
      u.notify("MR changed remotely. Copy your edits and reopen before saving.", vim.log.levels.WARN)
      return false
    end
    return M.edit_summary()
  end

  local function refresh_info()
    if not current() then
      return
    end
    state.load_info(function(data)
      local fresh = data.info
      local title_ok = refresh_field(M.title_bufnr, { title }, { fresh.title })
      local description_ok =
        refresh_field(M.description_bufnr, description_lines, common.build_content(fresh.description))
      verified = title_ok and description_ok
      if not verified then
        u.notify("MR changed remotely. Copy your edits and reopen before saving.", vim.log.levels.WARN)
      end
      title, description = fresh.title, fresh.description
      session.unverified_info = nil
      M.update_summary_details()
      git.check_mr_in_good_condition()
    end, function(err)
      if not current() then
        return
      end
      refresh_error = "MR summary refresh failed. Copy your edits and reopen the summary to retry."
      local message = err and string.format("%s %s: %s", refresh_error, err.message, err.error) or refresh_error
      u.notify(message, vim.log.levels.ERROR)
    end, current)
  end

  local function refresh_details()
    M.refresh_checks()
    if not state.LABELS then
      client.send_request(state.dependencies.labels.endpoint, "GET", nil, function(data)
        if current() then
          state.LABELS = u.ensure_table(data.labels)
          M.update_summary_details()
        end
      end)
    end
  end

  vim.schedule(function()
    if not current() then
      return
    end
    vim.api.nvim_buf_set_lines(description_popup.bufnr, 0, -1, false, description_lines)
    vim.api.nvim_buf_set_lines(title_popup.bufnr, 0, -1, false, { title })

    if info_popup then
      M.update_details_popup(info_popup.bufnr, info_lines)
    end

    popup.set_popup_keymaps(
      description_popup,
      submit,
      miscellaneous.attach_file,
      { cb = exit, action_before_close = true, save_to_temp_register = true }
    )
    popup.set_popup_keymaps(title_popup, submit, nil, { cb = exit, action_before_close = true })
    if info_popup then
      popup.set_popup_keymaps(info_popup, submit, nil, { cb = exit, action_before_close = true })
    end
    -- Window cleanup must also run when the default mappings are disabled.
    for _, pane in ipairs(popups) do
      vim.api.nvim_create_autocmd("BufWinLeave", {
        buffer = pane.bufnr,
        group = require("gitlab.autocmd"),
        callback = exit,
        once = true,
      })
    end
    popup.set_cycle_popups_keymaps(popups)

    vim.api.nvim_set_current_buf(description_popup.bufnr)

    if session.saving then
      -- A GET issued before the preceding PUT completes can verify an obsolete draft.
      session.saving.resume = refresh_info
    elseif cached then
      refresh_info()
    else
      git.check_mr_in_good_condition()
    end
    if info_popup then
      refresh_details()
    end
  end)
end

local load_summary = async.sequence({}, function()
  if state.INFO then
    open(true)
    return
  end

  local session, previous_layout = state.session, M.layout
  client.send_request(state.dependencies.info.endpoint, "GET", nil, function(data)
    if not state.go_server_running or state.session ~= session or M.layout ~= previous_layout then
      return
    end
    if state.INFO then
      if state.INFO.id == data.info.id then
        open(true)
      end
      return
    end
    state.INFO = data.info
    open(false)
  end)
end)

M.toggle = function()
  if M.layout_visible then
    close(M.layout)
    return
  end
  load_summary()
end

---Update the contents and layout of the summary popup.
M.update_summary_details = function()
  if not current_layout(M.layout) or not M.info_popup or not M.info_popup.bufnr then
    return
  end
  local details_lines = state.settings.info.enabled and M.build_info_lines() or { "" }
  local internal_layout = M.create_internal_layout(details_lines, M.title_popup, M.description_popup, M.info_popup)
  M.layout:update(M.get_outer_layout_config(), internal_layout)
  M.update_details_popup(M.info_popup.bufnr, details_lines)
end

---Update the contents of the Details buffer.
---@param bufnr integer Buffer number of the details window
---@param info_lines string[] The new Detail contents to set in the buffer
M.update_details_popup = function(bufnr, info_lines)
  u.switch_can_edit_buf(bufnr, true)
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, info_lines)
  u.switch_can_edit_buf(bufnr, false)
  M.color_details(bufnr) -- Color values in details popup
end

---Return the mergeability checks statuses and descriptions.
---@return string[]
local make_mergeability_checks = function()
  if M.checks_status then
    return { M.checks_status }
  end
  local lines = {}
  for _, check in ipairs(state.MERGEABILITY or {}) do
    local status = state.settings.mergeability_checks.statuses[check.status]
    if status == nil then
      u.notify(string.format("Unknown mergeability check status: %s", check.status), vim.log.levels.ERROR)
    end
    if status then
      local description = state.settings.mergeability_checks.checks[check.identifier]
      if description == nil then
        u.notify(string.format("Unknown mergeability check identifier: %s", check.identifier), vim.log.levels.ERROR)
      end
      if description then
        table.insert(lines, status .. " " .. description)
      end
    end
  end
  return lines
end

---Build a list of metadata about the current MR.
---Only builds the lines that users include in their state.settings.info.fields list.
---TODO: Consider splitting this into simpler functions and calculating `options` lazily
---only when necessary.
---@return string[]
M.build_info_lines = function()
  local info = state.INFO
  local options = {
    author = {
      title = "Author",
      content = function()
        local author = info.author
        if type(author) ~= "table" or type(author.username) ~= "string" or type(author.name) ~= "string" then
          return "Unavailable"
        end
        return "@" .. author.username .. " (" .. author.name .. ")"
      end,
    },
    created_at = { title = "Created", content = u.format_to_local(info.created_at, vim.fn.strftime("%z")) },
    updated_at = { title = "Updated", content = u.time_since(info.updated_at) },
    state = {
      title = "State",
      content = function()
        if type(info.state) ~= "string" or info.state == "" then
          return "Unavailable"
        end
        local name = info.state:gsub("^%l", string.upper)
        local age = git.mr_state_age(info)
        return age and string.format("%s (%s)", name, age) or name
      end,
    },
    detailed_merge_status = { title = "Merge Status", content = info.detailed_merge_status },
    draft = { title = "Draft", content = (info.draft and "Yes" or "No") },
    conflicts = { title = "Merge Conflicts", content = (info.has_conflicts and "Yes" or "No") },
    assignees = { title = "Assignees", content = u.make_readable_list(info.assignees, "name") },
    reviewers = { title = "Reviewers", content = u.make_readable_list(info.reviewers, "name") },
    branch = { title = "Branch", content = info.source_branch },
    labels = { title = "Labels", content = table.concat(info.labels, ", ") },
    target_branch = { title = "Target Branch", content = info.target_branch },
    auto_merge = { title = "Auto-merge", content = (info.merge_when_pipeline_succeeds and "Yes" or "No") },
    delete_branch = {
      title = "Delete Source Branch",
      content = (info.force_remove_source_branch and "Yes" or "No"),
    },
    squash = { title = "Squash Commits", content = (info.squash and "Yes" or "No") },
    pipeline = {
      title = "Pipeline Status",
      content = function()
        local pipeline = info.head_pipeline ~= vim.NIL and info.head_pipeline or info.pipeline
        if type(pipeline) ~= "table" or (type(pipeline) == "table" and u.table_size(pipeline) == 0) then
          return ""
        end
        return pipeline.status
      end,
    },
    web_url = { title = "MR URL", content = info.web_url },
    mergeability_checks = { title = "Mergeability checks", content = make_mergeability_checks },
  }

  local longest_used = ""
  for _, v in ipairs(state.settings.info.fields) do
    if v == "merge_status" then
      v = "detailed_merge_status"
    end -- merge_status was deprecated, see https://gitlab.com/gitlab-org/gitlab/-/issues/3169#note_1162532204
    if options[v] == nil then
      u.notify(string.format("Invalid field in settings.info.fields: '%s'", v), vim.log.levels.ERROR)
    else
      local title = options[v].title
      if vim.fn.strcharlen(title) > vim.fn.strcharlen(longest_used) then
        longest_used = title
      end
    end
  end

  ---Return the padding (no-break spaces) between the row title and content to make the contents on
  ---individual rows aligned.
  ---@param title string The title of the current row or multi-line section
  ---@return string
  local function get_padding(title)
    local offset = vim.fn.strcharlen(longest_used) - vim.fn.strcharlen(title)
    return string.rep(nbsp, offset + 3)
  end

  local result = {}
  for _, v in ipairs(state.settings.info.fields) do
    if v == "merge_status" then
      v = "detailed_merge_status"
    end
    local row = options[v]
    local title_prefix = "* " .. row.title .. get_padding(row.title)
    local content = type(row.content) == "function" and row.content() or row.content
    if type(content) == "table" then
      -- Multi-line content
      local padding = string.rep(nbsp, vim.fn.strcharlen(title_prefix))
      for i, line in ipairs(#content > 0 and content or { "" }) do
        table.insert(result, (i == 1 and title_prefix or padding) .. line)
      end
    else
      -- Single-line content
      table.insert(result, title_prefix .. (content or ""))
    end
  end
  return result
end

---Send the new MR description to the Go server.
M.edit_summary = function()
  local description = u.get_buffer_text(M.description_bufnr)
  local title = u.get_buffer_text(M.title_bufnr):gsub("\n", " ")
  local body = { title = title, description = description }
  local session, id = state.session, state.INFO.id
  local saving = {}
  session.saving = saving
  local function finish()
    session.saving = nil
    if saving.resume then
      saving.resume()
    end
  end
  local function failed(err)
    if err then
      client.notify_error(err)
    else
      u.notify("Could not confirm the MR summary update.", vim.log.levels.ERROR)
    end
    finish()
  end
  client.send_request("/mr/summary", "PUT", body, function(data)
    local mr = data.mr
    if type(mr) ~= "table" or type(mr.title) ~= "string" or type(mr.description) ~= "string" then
      return failed()
    end
    if state.is_current_mr(session, id) then
      state.confirm_info_field("description", mr.description)
      state.confirm_info_field("title", mr.title)
      u.notify(data.message, vim.log.levels.INFO)
    end
    finish()
  end, failed)
end

---Create the Summary layout and individual popups that make up the Layout.
---@param info_lines string[] Table of strings that make up the details content
---@return NuiLayout, NuiPopup, NuiPopup, NuiPopup
M.create_layout = function(info_lines)
  local settings = u.merge(state.settings.popup, state.settings.popup.summary or {})
  local title_popup = Popup(popup.create_box_popup_state(nil, false, settings))
  M.title_bufnr = title_popup.bufnr
  local description_popup = Popup(popup.create_popup_state({ title = "Description", user_settings = settings }))
  M.description_bufnr = description_popup.bufnr
  local details_popup
  if state.settings.info.enabled then
    details_popup = Popup(popup.create_box_popup_state("Details", false, settings))
  end

  local internal_layout = M.create_internal_layout(info_lines, title_popup, description_popup, details_popup)

  local layout = Layout(M.get_outer_layout_config(), internal_layout)

  popup.set_up_autocommands(description_popup, layout, vim.api.nvim_get_current_win())

  return layout, title_popup, description_popup, details_popup
end

---Create the internal layout of the Summary and individual popups that make up the Layout.
---@param info_lines string[] Table of strings that make up the details content
---@param title_popup NuiPopup
---@param description_popup NuiPopup
---@param details_popup NuiPopup
---@return NuiLayout.Box
M.create_internal_layout = function(info_lines, title_popup, description_popup, details_popup)
  local internal_layout
  if state.settings.info.enabled then
    if state.settings.info.horizontal then
      local max_line_length = u.get_max_length(info_lines)
      internal_layout = Layout.Box({
        Layout.Box(title_popup, { size = 3 }),
        Layout.Box({
          Layout.Box(details_popup, { size = max_line_length + 3 }),
          Layout.Box(description_popup, { grow = 1 }),
        }, { dir = "row", size = "95%" }),
      }, { dir = "col" })
    else
      internal_layout = Layout.Box({
        Layout.Box(title_popup, { size = 3 }),
        Layout.Box(description_popup, { grow = 1 }),
        Layout.Box(details_popup, { size = #info_lines + 3 }),
      }, { dir = "col" })
    end
  else
    internal_layout = Layout.Box({
      Layout.Box(title_popup, { size = 3 }),
      Layout.Box(description_popup, { grow = 1 }),
    }, { dir = "col" })
  end
  return internal_layout
end

---Create the config for the outer Layout of the Summary.
---@return nui_layout_options
M.get_outer_layout_config = function()
  local settings = u.merge(state.settings.popup, state.settings.popup.summary or {})
  return {
    position = settings.position,
    relative = "editor",
    size = {
      width = settings.width,
      height = settings.height,
    },
  }
end

---Return the highlight definition map.
---Use a light background color (the foreground color of Normal highlight) when
---vim.o.background and the `color` are dark.
---@param color string Color definition, e.g., "#dc143c"
---@return vim.api.keyset.highlight
local function label_hl(color)
  local r, g, b = color:match("%#(%x%x)(%x%x)(%x%x)")
  local luminance = (0.299 * tonumber(r, 16) + 0.587 * tonumber(g, 16) + 0.114 * tonumber(b, 16)) / 255
  local normal = vim.api.nvim_get_hl(0, { name = "Normal", link = false })
  local normal_fg = normal.fg and string.format("#%06x", normal.fg) or "#ffffff"
  local bg = (vim.o.background == "dark" and luminance < 0.5) and normal_fg or nil
  return { fg = color, bg = bg }
end

---Colorize the details buffer
---@param bufnr integer The buffer number of the Details popup
M.color_details = function(bufnr)
  local details_namespace = vim.api.nvim_create_namespace("Details")
  for i, line in ipairs(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)) do
    if line:match("^* Labels") then
      for j, label in ipairs(state.LABELS or {}) do
        local start_idx, end_idx = line:find(label.Name, 1, true)
        if start_idx ~= nil and end_idx ~= nil then
          vim.api.nvim_set_hl(0, ("label" .. j), label_hl(label.Color))
          vim.hl.range(bufnr, details_namespace, ("label" .. j), { i - 1, start_idx - 1 }, { i - 1, end_idx })
        end
      end
    elseif line:match("^* State") then
      local start_idx, end_idx, name = line:find(nbsp .. "(%a+)")
      local hl = ({ Opened = "DiagnosticOk", Merged = "GitLabMerged", Closed = "DiagnosticError" })[name]
      if hl then
        if hl == "GitLabMerged" then
          vim.api.nvim_set_hl(0, hl, { fg = "#a371f7", ctermfg = 141, default = true })
        end
        vim.hl.range(bufnr, details_namespace, hl, { i - 1, start_idx + #nbsp - 1 }, { i - 1, end_idx })
      end
    elseif line:match("^* Merge Status") then
      local status = line:match("[^" .. nbsp .. "]-$")
      local hl = ({
        blocked_status = "DiagnosticError",
        broken_status = "DiagnosticError",
        checking = "DiagnosticInfo",
        ci_must_pass = "DiagnosticWarn",
        ci_still_running = "DiagnosticInfo",
        discussions_not_resolved = "DiagnosticWarn",
        draft_status = "Comment",
        external_status_checks = "DiagnosticHint",
        mergeable = "DiagnosticOK",
        not_approved = "DiagnosticWarn",
        not_open = "NonText",
        policies_denied = "DiagnosticError",
        unchecked = "NonText",
      })[status] or "Normal"
      local start_idx, end_idx = line:find("[^" .. nbsp .. "]-$")
      vim.hl.range(bufnr, details_namespace, hl, { i - 1, start_idx - 1 }, { i - 1, end_idx })
    elseif line:match("^* Branch") or line:match("^* Target Branch") then
      local start_idx, end_idx = line:find("[^" .. nbsp .. "]-$")
      vim.hl.range(bufnr, details_namespace, "Title", { i - 1, start_idx - 1 }, { i - 1, end_idx })
    elseif line:match("^* Pipeline") then
      local status = line:match("[^" .. nbsp .. "]-$")
      local hl = ({
        canceled = "DiagnosticWarn",
        created = "DiagnosticInfo",
        failed = "DiagnosticError",
        manual = "DiagnosticHint",
        pending = "DiagnosticWarn",
        running = "DiagnosticInfo",
        skipped = "Comment",
        success = "DiagnosticOK",
        unknown = "NonText",
      })[status] or "Normal"
      local start_idx, end_idx = line:find("[^" .. nbsp .. "]-$")
      vim.hl.range(bufnr, details_namespace, hl, { i - 1, start_idx - 1 }, { i - 1, end_idx })
    elseif line:match(nbsp .. "No$") or line:match(nbsp .. "Yes$") then
      local start_idx, end_idx = line:find("[^" .. nbsp .. "]-$")
      vim.api.nvim_set_hl(0, "boolean", { link = "Constant" })
      vim.hl.range(bufnr, details_namespace, "boolean", { i - 1, start_idx - 1 }, { i - 1, end_idx })
    end
  end
end

return M
