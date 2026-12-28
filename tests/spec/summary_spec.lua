local gitlab = require("gitlab")
local summary = require("gitlab.actions.summary")
local state = require("gitlab.state")
local client = require("gitlab.client")
local server = require("gitlab.server")
local git_async = require("gitlab.git_async")
local u = require("gitlab.utils")

describe("MR summary", function()
  local saved, requests, info, submitted
  local function take(endpoint)
    for i, request in ipairs(requests) do
      if request.endpoint == endpoint then
        return table.remove(requests, i)
      end
    end
    error("No pending request for " .. endpoint)
  end

  local function respond(endpoint, data)
    take(endpoint).success(data)
  end

  local function fail(endpoint)
    local request = take(endpoint)
    if request.failure then
      request.failure()
    end
  end

  local function details()
    return u.get_buffer_text(summary.info_popup.bufnr)
  end

  local function title()
    return vim.api.nvim_buf_get_lines(summary.title_bufnr, 0, 1, false)[1]
  end

  local function wait_for_popup()
    assert.is_true(vim.wait(1000, function()
      return summary.layout_visible and title() == "Cached"
    end))
  end

  local function submit()
    vim.api.nvim_set_current_win(summary.description_popup.winid)
    vim.api.nvim_feedkeys(state.settings.keymaps.popup.perform_action, "xt", false)
  end

  before_each(function()
    saved = {
      state = vim.tbl_extend("force", {}, state),
      check = git_async.check_current_branch_up_to_date_on_remote,
      request = client.send_request,
      notify = u.notify,
      select = vim.ui.select,
      system = vim.system,
      build = server.build,
      get_version = server.get_version,
      ahead = git_async.get_ahead_behind,
      branch = require("gitlab.git").get_remote_branch,
      clean = require("gitlab.git").has_clean_tree,
    }
    git_async.check_current_branch_up_to_date_on_remote = function() end
    u.notify = function() end
    requests, submitted = {}, nil
    info = {
      id = 42,
      title = "Cached",
      description = "Body",
      author = { name = "A", username = "a" },
      created_at = "2026-01-01T00:00:00.000Z",
      updated_at = "2026-01-01T00:00:00.000Z",
      labels = {},
      reviewers = {},
      assignees = {},
      detailed_merge_status = "checking",
    }
    state.discussion_tree = vim.deepcopy(state.discussion_tree)
    state.clear_data()
    state.settings = vim.deepcopy(state.settings)
    state.settings.info.fields = { "merge_status", "labels", "mergeability_checks" }
    state.initialized, state.go_server_running = true, true
    state.INFO, state.MERGEABILITY, state.LABELS = info, {}, {}
    client.send_request = function(endpoint, method, body, callback, on_error)
      if method == "PUT" and endpoint == "/mr/summary" then
        submitted = body
      end
      table.insert(requests, { endpoint = endpoint, success = callback, failure = on_error, body = body })
    end
  end)

  after_each(function()
    if summary.layout_visible then
      gitlab.summary()
    end
    git_async.check_current_branch_up_to_date_on_remote = saved.check
    vim.system = saved.system
    server.build, server.get_version = saved.build, saved.get_version
    git_async.get_ahead_behind = saved.ahead
    require("gitlab.git").get_remote_branch = saved.branch
    require("gitlab.git").has_clean_tree = saved.clean
    vim.ui.select = saved.select
    client.send_request, u.notify = saved.request, saved.notify
    for key in pairs(state) do
      state[key] = saved.state[key]
    end
    for key, value in pairs(saved.state) do
      state[key] = value
    end
  end)

  local function assert_state_highlight(name, group)
    local buf = summary.info_popup.bufnr
    local ns = vim.api.nvim_create_namespace("Details")
    for i, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
      if line:match("^%* State") then
        local row = i - 1
        local marks = vim.api.nvim_buf_get_extmarks(buf, ns, { row, 0 }, { row, -1 }, { details = true })
        assert.equals(1, #marks)
        local mark = marks[1]
        assert.equals(group, mark[4].hl_group)
        assert.equals(row, mark[4].end_row)
        assert.equals(name, line:sub(mark[3] + 1, mark[4].end_col))
        return
      end
    end
    error("Missing State row")
  end

  it("shows and highlights the default MR state separately from mergeability on refresh", function()
    state.settings.info.fields = saved.state.settings.info.fields
    info.state = "opened"
    gitlab.summary()
    wait_for_popup()
    assert_state_highlight("Opened", "DiagnosticOk")
    local merged = vim.tbl_extend("force", info, {
      state = "merged",
      merged_at = "2025-12-20T12:00:00.000Z",
      closed_at = "2025-12-10T12:00:00.000Z",
      detailed_merge_status = "not_open",
    })
    respond("/mr/info", { info = merged })
    assert_state_highlight("Merged", "GitLabMerged")
    assert.is_truthy(details():find("Merged (" .. u.time_since(merged.merged_at) .. ")", 1, true))
    assert.matches("%* Merge Status.+not_open", details())
  end)

  it("allows hiding or moving state and shows the closure time", function()
    info.state, info.closed_at = "closed", "2025-12-10T12:00:00.000Z"
    assert.is_nil(table.concat(summary.build_info_lines()):find("* State", 1, true))
    state.settings.info.fields = { "merge_status", "state" }
    gitlab.summary()
    wait_for_popup()
    assert_state_highlight("Closed", "DiagnosticError")
    local line = vim.api.nvim_buf_get_lines(summary.info_popup.bufnr, 1, 2, false)[1]
    assert.is_truthy(line:find("Closed (" .. u.time_since(info.closed_at) .. ")", 1, true))
  end)

  it("still shows the state and warns when the closure time is missing", function()
    info.state, info.closed_at = "closed", vim.NIL
    state.settings.info.fields = { "state" }
    assert.matches("^%* State.+Closed$", summary.build_info_lines()[1])
    local warning
    u.notify = function(message, level)
      warning = { message, level }
    end
    require("gitlab.git").check_mr_in_good_condition()
    assert.same({ "This MR was closed", vim.log.levels.WARN }, warning)
  end)

  local function mock_starts()
    state.go_server_running = false
    state.INFO = nil
    state.settings.server = { binary = "fake", binary_provided = true }
    local starts = {}
    vim.system = function(args, opts, on_exit)
      assert.equals("fake", args[1])
      table.insert(starts, { stdout = opts.stdout, exit = on_exit })
      return { kill = function() end }
    end
    return starts
  end

  it("shares one cold server and binds the popup to that server", function()
    local starts = mock_starts()
    local previous = state.session
    gitlab.summary()
    gitlab.summary()
    assert.equals(1, #starts)
    starts[1].stdout(nil, "Server started on port: 4444\n")
    assert.is_true(vim.wait(500, function()
      return state.go_server_running
    end))
    assert.is_true(state.session ~= previous)
    assert.equals("4444", state.settings.server.port)
    respond("/mr/info", { info = info })
    wait_for_popup()
    local late = take("/mr/info")
    server.start(function() end)
    starts[2].stdout(nil, "Server started on port: 5555\n")
    assert.is_true(vim.wait(500, function()
      return state.settings.server.port == "5555"
    end))
    late.success({ info = info })
    assert.is_nil(state.INFO)
    state.INFO = vim.deepcopy(info)
    submit()
    assert.is_nil(submitted)
  end)

  it("reports a throwing startup callback and still runs the next command once", function()
    local starts = mock_starts()
    local errors = {}
    u.notify = function(message, level)
      if level == vim.log.levels.ERROR then
        table.insert(errors, message)
      end
    end
    gitlab.data({}, function()
      error("startup callback failed")
    end)
    gitlab.summary()
    starts[1].stdout(nil, "Server started on port: 4444\n")
    assert.is_true(vim.wait(500, function()
      return state.go_server_running
    end))
    assert.equals(1, #requests)
    assert.equals("/mr/info", requests[1].endpoint)
    assert.equals(1, #errors)
    assert.matches("startup callback failed", errors[1])
    assert.matches("stack traceback", errors[1])
  end)

  for _, rebuilt in ipairs({ true, false }) do
    it("only releases startup callbacks after a matching rebuild (success = " .. tostring(rebuilt) .. ")", function()
      local starts = mock_starts()
      state.settings.server.binary_provided = false
      local builds, calls = {}, {}
      server.build = function(force)
        table.insert(builds, force)
        return not force or rebuilt
      end
      server.get_version = function(cb)
        cb({ plugin_version = "new", binary_version = "old" })
      end
      local function start(name)
        server.build_and_start(function()
          table.insert(calls, { name, state.settings.server.port })
        end)
      end
      start("first")
      start("second")
      assert.equals(1, #starts)
      starts[1].stdout(nil, "Server started on port: 4444\n")
      assert.is_true(vim.wait(500, function()
        return #requests == 1
      end))
      assert.same({}, calls)
      respond("/shutdown", {})
      assert.same({ false, true }, builds)
      assert.same({}, calls)
      if not rebuilt then
        assert.equals(1, #starts)
        server.get_version = function(cb)
          cb({ plugin_version = "new", binary_version = "new" })
        end
        start("retry")
      end
      assert.equals(2, #starts)
      starts[2].stdout(nil, "Server started on port: 5555\n")
      assert.is_true(vim.wait(500, function()
        return state.go_server_running
      end))
      if rebuilt then
        assert.same({ { "first", "5555" }, { "second", "5555" } }, calls)
      else
        assert.same({ { "retry", "5555" } }, calls)
      end
    end)
  end

  it("waits for a complete startup line across chunks, including split port digits", function()
    local starts = mock_starts()
    gitlab.summary()
    starts[1].stdout(nil, "log\nServer started on ")
    gitlab.summary()
    starts[1].stdout(nil, "port:  55")
    vim.wait(10)
    local early = #requests
    starts[1].stdout(nil, "55\r\nmore output\n")
    local ready = vim.wait(500, function()
      return #requests == 2
    end)
    if not ready then
      starts[1].exit({ code = 0 })
    end
    assert.equals(1, #starts)
    assert.equals(0, early)
    assert.is_true(ready)
    assert.equals("5555", state.settings.server.port)
  end)

  it("does not activate on a partial port number", function()
    local starts = mock_starts()
    gitlab.summary()
    starts[1].stdout(nil, "Server started on port:  44")
    vim.wait(10)
    local early = #requests
    starts[1].stdout(nil, "44\n")
    assert.is_true(vim.wait(500, function()
      return #requests == 1
    end))
    assert.equals(0, early)
    assert.equals("4444", state.settings.server.port)
  end)

  it("allows retry after a process exits before reporting its port", function()
    local starts = mock_starts()
    gitlab.summary()
    starts[1].exit({ code = 1, signal = 0, stderr = "failed" })
    vim.wait(10)
    gitlab.summary()
    assert.equals(2, #starts)
    starts[2].stdout(nil, "Server started on port: 5555\n")
    assert.is_true(vim.wait(500, function()
      return #requests == 1
    end))
    assert.equals("5555", state.settings.server.port)
  end)

  it("isolates discussion counters from late success and failure after restart", function()
    git_async.get_ahead_behind = function() end
    require("gitlab.git").get_remote_branch = function()
      return "origin/test"
    end
    local drafts = require("gitlab.actions.draft_notes")
    local discussions = require("gitlab.actions.discussions")
    local function stale()
      error("stale refresh")
    end
    drafts.load_draft_notes(stale)
    discussions.load_discussions(stale)
    local first, second = requests[1], requests[2]
    requests = {}
    assert.equals(2, state.discussion_tree.updating)
    state.clear_data()
    assert.equals(0, state.discussion_tree.updating)
    drafts.load_draft_notes(function() end)
    first.success({ draft_notes = {} })
    second.failure()
    assert.equals(1, state.discussion_tree.updating)
    requests[1].success({ draft_notes = {} })
    assert.equals(0, state.discussion_tree.updating)
  end)

  -- Generate independent Busted cases so a failure identifies the exact interleaving.
  local function matrix(name, axes, run)
    local function expand(row)
      local axis = axes[#row + 1]
      if not axis then
        it(name .. " / " .. table.concat(row, " / "), function()
          run(unpack(row))
        end)
        return
      end
      for _, value in ipairs(axis) do
        expand(vim.list_extend(vim.list_slice(row), { value }))
      end
    end
    expand({})
  end

  -- Opening depends on INFO alone, regardless of the latency of optional requests.
  matrix("opening", { { "cold", "cached" }, { "details", "no details" } }, function(cache, mode)
    state.settings.info.enabled = mode == "details"
    state.LABELS, state.MERGEABILITY = nil, nil
    if cache == "cold" then
      state.INFO = nil
    end
    gitlab.summary()
    if cache == "cold" then
      assert.is_false(summary.layout_visible)
      assert.equals(1, #requests)
      respond("/mr/info", { info = info })
    end
    wait_for_popup()
    if cache == "cached" then
      take("/mr/info")
    end
    if mode == "details" then
      take("/mr/label")
      take("/mr/info/mergeability")
    end
    assert.equals(0, #requests)
    gitlab.summary()
    assert.is_false(summary.layout_visible)
    assert.equals(0, #requests)
  end)

  matrix("session isolation", { { "same MR", "different MR" }, { "success", "failure" } }, function(mr, outcome)
    state.LABELS = { { Name = "A", Color = "#ffffff" } }
    vim.ui.select = function(_, _, choose)
      choose("A")
    end
    gitlab.add_label()
    local put = take("/mr/label")
    gitlab.summary()
    wait_for_popup()
    local read, checks = take("/mr/info"), take("/mr/info/mergeability")
    state.clear_data()
    state.INFO = vim.tbl_extend("force", info, { id = mr == "same MR" and 42 or 43, labels = { "B" } })
    if outcome == "success" then
      read.success({ info = vim.tbl_extend("force", info, { title = "Obsolete" }) })
      checks.success({ mergeability_checks = {} })
      put.success({ labels = { "A" }, message = "Added" })
    else
      read.failure()
      checks.failure()
      put.failure({ message = "Update failed", error = "unexpected EOF" })
    end
    assert.equals("Cached", state.INFO.title)
    assert.same({ "B" }, state.INFO.labels)
    assert.is_nil(state.MERGEABILITY)
    submit()
    assert.is_nil(submitted)
    assert.equals(0, #requests)
  end)

  matrix(
    "draft safety",
    { { "title", "description" }, { "failed", "conflicting", "unchanged" } },
    function(field, result)
      gitlab.summary()
      wait_for_popup()
      local buffer = summary[field .. "_bufnr"]
      vim.api.nvim_buf_set_lines(buffer, 0, -1, false, { "Draft" })
      submit()
      assert.is_nil(submitted)
      local remote = vim.deepcopy(info)
      if result == "failed" then
        fail("/mr/info")
      else
        if result == "conflicting" then
          remote[field] = "Remote"
        end
        respond("/mr/info", { info = remote })
      end
      submit()
      if result == "unchanged" then
        assert.equals("Draft", submitted[field])
      else
        assert.is_nil(submitted)
        assert.is_true(summary.layout_visible)
        assert.equals("Draft", u.get_buffer_text(buffer))
      end
    end
  )

  it("does not mount a second layout for overlapping first opens", function()
    state.INFO = nil
    gitlab.summary()
    gitlab.summary()
    respond("/mr/info", { info = info })
    local layout = summary.layout
    respond("/mr/info", { info = vim.tbl_extend("force", info, { title = "Late" }) })
    wait_for_popup()
    assert.equals(layout, summary.layout)
    assert.equals(info, state.INFO)
  end)

  matrix("background INFO failure", { { "empty", "API error" }, { "active", "reopened" } }, function(reply, popup)
    local messages = {}
    u.notify = function(message)
      table.insert(messages, message)
    end
    gitlab.summary()
    wait_for_popup()
    local read = take("/mr/info")
    respond("/mr/info/mergeability", { mergeability_checks = {} })
    if popup == "reopened" then
      gitlab.summary()
      gitlab.summary()
      wait_for_popup()
      respond("/mr/info", { info = vim.deepcopy(info) })
    end
    vim.api.nvim_buf_set_lines(summary.title_bufnr, 0, -1, false, { "Draft" })
    if reply == "empty" then
      -- Exercise the client's empty-body path with a successful curl exit.
      vim.system = function(_, _, done)
        done({ code = 0, signal = 0, stdout = "", stderr = "" })
      end
      local finished = false
      saved.request("/mr/info", "GET", nil, read.success, function(err)
        read.failure(err)
        finished = true
      end)
      vim.system = saved.system
      assert.is_true(vim.wait(500, function()
        return finished
      end))
    else
      read.failure({ message = "Refresh failed", error = "timeout" })
    end
    if popup == "reopened" then
      assert.same({}, messages)
      submit()
      assert.equals("Draft", submitted.title)
      return
    end
    assert.matches("Copy.*reopen", messages[1])
    if reply == "API error" then
      assert.matches("timeout", table.concat(messages, " "))
    end
    local count = #messages
    submit()
    assert.is_true(#messages > count)
    assert.matches("Copy.*reopen", messages[#messages])
    assert.is_nil(submitted)
    assert.is_true(summary.layout_visible)
    assert.equals("Draft", title())
  end)

  it("drops initial info from a previous session on the same port", function()
    state.settings.server.port = "4321"
    state.INFO = nil
    gitlab.summary()
    state.clear_data()
    respond("/mr/info", { info = info })
    assert.is_nil(state.INFO)
    assert.is_false(summary.layout_visible)
  end)

  it("prevents old shared requests from repopulating INFO after a restart", function()
    local function stale_callback()
      error("A previous session must not publish its data")
    end
    gitlab.data({ { type = "info", refresh = true } }, stale_callback)
    state.load_new_state("info", stale_callback)
    state.clear_data()
    respond("/mr/info", { info = info })
    respond("/mr/info", { info = info })
    assert.is_nil(state.INFO)
  end)

  it("rejects a previous session even if the same MR is selected again", function()
    gitlab.summary()
    wait_for_popup()
    state.clear_data()
    state.INFO = vim.deepcopy(info)
    respond("/mr/info", { info = vim.tbl_extend("force", info, { title = "Late" }) })
    respond("/mr/info/mergeability", { mergeability_checks = {} })
    assert.equals("Cached", state.INFO.title)
    assert.is_nil(state.MERGEABILITY)
    submit()
    assert.is_nil(submitted)
  end)

  it("still opens if another caller loaded this MR first", function()
    state.INFO = nil
    gitlab.summary()
    local first = take("/mr/info")
    gitlab.data({ { type = "info", refresh = true } }, function() end)
    respond("/mr/info", { info = info })
    first.success({ info = vim.tbl_extend("force", info, { title = "Older" }) })
    wait_for_popup()
    assert.equals("Cached", state.INFO.title)
  end)

  local function open_verified()
    gitlab.summary()
    wait_for_popup()
    respond("/mr/info", { info = vim.deepcopy(info) })
    respond("/mr/info/mergeability", { mergeability_checks = {} })
  end

  local function save_title()
    open_verified()
    vim.api.nvim_buf_set_lines(summary.title_bufnr, 0, -1, false, { "Saved" })
    submit()
    assert.equals("Saved", submitted.title)
    submitted = nil
  end

  it("waits for an outstanding save before verifying a reopened draft", function()
    save_title()
    gitlab.summary()
    wait_for_popup()
    for _, request in ipairs(requests) do
      assert.is_not.equal("/mr/info", request.endpoint)
    end
    vim.api.nvim_buf_set_lines(summary.description_bufnr, 0, -1, false, { "Second edit" })
    submit()
    assert.is_nil(submitted)
    local saved_mr = vim.tbl_extend("force", info, { title = "Saved" })
    respond("/mr/summary", { message = "Saved", mr = saved_mr })
    respond("/mr/info", { info = saved_mr })
    assert.equals("Saved", title())
    submit()
    assert.same({ title = "Saved", description = "Second edit" }, submitted)
  end)

  it("resumes verification after a failed save", function()
    save_title()
    gitlab.summary()
    wait_for_popup()
    fail("/mr/summary")
    respond("/mr/info", { info = info })
    submit()
    assert.equals("Cached", submitted.title)
  end)

  matrix("unconfirmed summary save", { { "missing", "null", "no title", "no description" } }, function(response)
    local replies = {
      missing = {},
      null = { mr = vim.NIL },
      ["no title"] = { mr = { description = "Changed" } },
      ["no description"] = { mr = { title = "Saved" } },
    }
    save_title()
    gitlab.summary()
    wait_for_popup()
    vim.api.nvim_buf_set_lines(summary.description_bufnr, 0, -1, false, { "Second edit" })
    local notification
    u.notify = function(message)
      notification = message
    end
    respond("/mr/summary", replies[response])
    assert.matches("Could not confirm", notification)
    assert.is_nil(state.session.saving)
    assert.equals("Cached", state.INFO.title)
    assert.equals("Body", state.INFO.description)
    submit()
    assert.is_nil(submitted)
    respond("/mr/info", { info = vim.tbl_extend("force", info, { title = "Saved" }) })
    submit()
    assert.same({ title = "Saved", description = "Second edit" }, submitted)
  end)

  it("ignores a successful save after switching MR", function()
    save_title()
    state.clear_data()
    state.INFO = vim.tbl_extend("force", info, { id = 43 })
    gitlab.summary()
    wait_for_popup()
    respond("/mr/summary", { message = "Saved", mr = { title = "Saved", description = "Old MR" } })
    assert.equals("Cached", title())
    assert.equals("Cached", state.INFO.title)
    assert.equals("Body", state.INFO.description)
  end)

  it("allows unchanged MR text to be submitted after approval replaces INFO", function()
    open_verified()
    vim.api.nvim_buf_set_lines(summary.title_bufnr, 0, -1, false, { "Draft" })
    gitlab.approve()
    respond("/mr/approve", { message = "Approved" })
    respond("/mr/info/mergeability", { mergeability_checks = {} })
    respond("/mr/info", { info = vim.deepcopy(info) })
    submit()
    assert.equals("Draft", submitted.title)
  end)

  it("rechecks conflicting parallel reads before accepting a draft", function()
    gitlab.summary()
    wait_for_popup()
    state.INFO = vim.deepcopy(info)
    local changed = vim.tbl_extend("force", info, { title = "New title" })
    respond("/mr/info", { info = changed })
    submit()
    assert.is_nil(submitted)
    respond("/mr/info", { info = changed })
    assert.equals("New title", title())
    submit()
    assert.equals("New title", submitted.title)
  end)

  it("does not submit over changed text after a same-MR reload", function()
    open_verified()
    state.INFO = vim.tbl_extend("force", info, { description = "New remote edit" })
    submit()
    assert.is_nil(submitted)
  end)

  it("uses refreshed labels when the picker completes after info", function()
    state.LABELS = { { Name = "B", Color = "#ffffff" } }
    local choose
    vim.ui.select = function(_, _, cb)
      choose = cb
    end
    gitlab.summary()
    wait_for_popup()
    gitlab.add_label()
    respond("/mr/info", { info = vim.tbl_extend("force", info, { labels = { "A" } }) })
    choose("B")
    assert.same({ "A", "B" }, take("/mr/label").body.labels)
  end)

  it("does not write unverified collections or submit a picker from another session", function()
    state.LABELS = { { Name = "B", Color = "#ffffff" } }
    local choose
    vim.ui.select = function(_, _, cb)
      choose = cb
    end
    gitlab.summary()
    wait_for_popup()
    gitlab.add_label()
    choose("B")
    assert.equals(2, #requests)
    respond("/mr/info", { info = info })
    gitlab.add_label()
    state.clear_data()
    state.INFO = vim.deepcopy(info)
    choose("B")
    assert.equals(1, #requests)
  end)

  it("does not submit a picker after its unverified popup closes", function()
    state.LABELS = { { Name = "B", Color = "#ffffff" } }
    local choose
    vim.ui.select = function(_, _, cb)
      choose = cb
    end
    gitlab.summary()
    wait_for_popup()
    gitlab.add_label()
    gitlab.summary()
    choose("B")
    assert.equals(2, #requests)
  end)

  for _, delayed in ipairs({ false, true }) do
    it(
      "blocks stale labels after closing an unverified summary "
        .. (delayed and "during picker setup" or "before picker setup"),
      function()
        local labels = { { Name = "B", Color = "#ffffff" } }
        state.LABELS = labels
        vim.ui.select = function(_, _, choose)
          choose("B")
        end
        gitlab.summary()
        wait_for_popup()
        if delayed then
          state.LABELS = nil
          gitlab.add_label()
        end
        gitlab.summary()
        local remote = vim.tbl_extend("force", info, { labels = { "A" } })
        respond("/mr/info", { info = remote })
        respond("/mr/info/mergeability", { mergeability_checks = {} })
        if delayed then
          respond("/mr/label", { labels = labels })
        else
          gitlab.add_label()
        end
        assert.equals(0, #requests)
        gitlab.summary()
        wait_for_popup()
        respond("/mr/info", { info = remote })
        gitlab.add_label()
        assert.same({ "A", "B" }, take("/mr/label").body.labels)
      end
    )
  end

  matrix("metadata after closing an unverified summary", {
    { "label", "reviewer", "assignee" },
    { "toggle", "discard", "quit", "popup disabled", "all disabled" },
    { "fresh", "failed retry", "already pending", "reopened", "approval", "conflicting" },
  }, function(kind, exit, scenario)
    state.settings.keymaps.disable_all = exit == "all disabled"
    state.settings.keymaps.popup.disable_all = exit == "popup disabled"
    local a, b = { id = 1, name = "A" }, { id = 2, name = "B" }
    state.PROJECT_MEMBERS = { a, b }
    state.LABELS = { { Name = "A", Color = "#ffffff" }, { Name = "B", Color = "#ffffff" } }
    if kind == "label" then
      a, b = "A", "B"
    end
    local remote = vim.tbl_extend("force", info, { [kind .. "s"] = { a } })
    local add = gitlab["add_" .. kind]
    local function refresh()
      gitlab.data({ { type = "info", refresh = true } }, function() end)
      return take("/mr/info")
    end
    local function close()
      if exit == "toggle" then
        gitlab.summary()
      else
        vim.api.nvim_set_current_win(summary.description_popup.winid)
        if exit == "discard" then
          vim.api.nvim_feedkeys(state.settings.keymaps.popup.discard_changes, "xt", false)
        else
          vim.cmd("quit!")
        end
      end
      assert.is_false(summary.layout_visible)
    end
    gitlab.summary()
    wait_for_popup()
    local stale = take("/mr/info")
    take("/mr/info/mergeability")
    local old_picker
    vim.ui.select = function(_, _, choose)
      old_picker = choose
    end
    add()
    vim.ui.select = function(_, _, choose)
      choose(b)
    end
    local pending = (scenario == "already pending" or scenario == "conflicting") and refresh()
    if scenario == "failed retry" then
      stale.failure()
    end
    close()
    if scenario ~= "failed retry" then
      stale.success({ info = vim.deepcopy(info) })
    end
    local recheck
    if scenario == "conflicting" then
      local newer = refresh()
      pending.success({ info = vim.deepcopy(info) })
      newer.success({ info = vim.deepcopy(remote) })
      recheck = take("/mr/info")
    elseif pending then
      pending.success({ info = vim.deepcopy(remote) })
    elseif scenario == "failed retry" then
      refresh().failure()
    elseif scenario == "reopened" then
      local previous = refresh()
      gitlab.summary()
      wait_for_popup()
      take("/mr/info")
      take("/mr/info/mergeability")
      close()
      previous.success({ info = vim.deepcopy(remote) })
    end
    add()
    assert.equals(0, #requests)
    if scenario == "approval" then
      gitlab.approve()
      respond("/mr/approve", { message = "Approved" })
      respond("/mr/info/mergeability", { mergeability_checks = {} })
      respond("/mr/info", { info = vim.deepcopy(remote) })
    else
      local recovery = recheck or refresh()
      recovery.success({ info = vim.deepcopy(remote) })
    end
    old_picker(b)
    assert.equals(0, #requests)
    add()
    local body = take("/mr/" .. kind).body
    assert.same(kind == "label" and { "A", "B" } or { 1, 2 }, body.labels or body.ids)
    assert.equals(0, #requests)
  end)

  matrix("summary layout ownership", {
    { "current", "other MR", "new session", "both changed" },
    { "approve", "revoke" },
    { "checks first", "INFO first" },
    { "success", "failure" },
  }, function(owner, action, order, outcome)
    gitlab.summary()
    wait_for_popup()
    respond("/mr/info", { info = vim.deepcopy(info) })
    respond("/mr/info/mergeability", { mergeability_checks = {} })
    local original = details()
    vim.api.nvim_buf_set_lines(summary.description_bufnr, 0, -1, false, { "Local draft" })

    if owner == "new session" or owner == "both changed" then
      state.clear_data()
    end
    local id = (owner == "other MR" or owner == "both changed") and 43 or info.id
    state.INFO = vim.tbl_extend("force", info, { id = id, labels = { "New-label" } })
    gitlab[action]()
    respond("/mr/" .. action, { message = "Updated" })
    local function check_layout()
      if owner ~= "current" then
        assert.equals(original, details())
      end
      assert.equals("Cached", title())
      assert.equals("Local draft", u.get_buffer_text(summary.description_bufnr))
    end
    check_layout()
    local function finish_info()
      if outcome == "success" then
        respond("/mr/info", { info = vim.deepcopy(state.INFO) })
      else
        fail("/mr/info")
      end
    end
    local function finish_checks()
      respond("/mr/info/mergeability", { mergeability_checks = { { identifier = "CONFLICT", status = "FAILED" } } })
    end
    if order == "checks first" then
      finish_checks()
      check_layout()
      finish_info()
    else
      finish_info()
      check_layout()
      finish_checks()
    end
    check_layout()
    assert.equals("FAILED", state.MERGEABILITY[1].status)
    if owner == "current" then
      assert.matches("New%-label", details())
      assert.matches("❌", details())
    else
      submit()
      assert.is_nil(submitted)
      check_layout()
    end
    assert.equals(0, #requests)
  end)

  it("rechecks parallel approval and summary reads with matching text but conflicting labels", function()
    state.LABELS = { { Name = "B", Color = "#ffffff" } }
    vim.ui.select = function(_, _, choose)
      choose("B")
    end
    gitlab.approve()
    respond("/mr/approve", { message = "Approved" })
    gitlab.summary()
    wait_for_popup()
    respond("/mr/info", { info = vim.deepcopy(info) })
    local remote = vim.tbl_extend("force", info, { labels = { "A" } })
    respond("/mr/info", { info = remote })
    gitlab.add_label()
    respond("/mr/info", { info = remote })
    gitlab.add_label()
    assert.same({ "A", "B" }, take("/mr/label").body.labels)
  end)

  it("blocks reviewer replacement while rechecking an approval read that conflicts with summary", function()
    local a, b = { id = 1, name = "A" }, { id = 2, name = "B" }
    state.PROJECT_MEMBERS = { a, b }
    vim.ui.select = function(_, _, choose)
      choose(b)
    end
    gitlab.summary()
    wait_for_popup()
    gitlab.approve()
    respond("/mr/approve", { message = "Approved" })
    respond("/mr/info", { info = vim.deepcopy(info) })
    local remote = vim.tbl_extend("force", info, { reviewers = { a } })
    respond("/mr/info", { info = remote })
    gitlab.add_reviewer()
    respond("/mr/info", { info = remote })
    gitlab.add_reviewer()
    assert.same({ 1, 2 }, take("/mr/reviewer").body.ids)
  end)

  for _, source in ipairs({ "approval", "data" }) do
    it("preserves a confirmed label PUT across a late INFO from " .. source, function()
      state.LABELS = { { Name = "A", Color = "#ffffff" }, { Name = "B", Color = "#ffffff" } }
      open_verified()
      if source == "approval" then
        gitlab.approve()
        respond("/mr/approve", { message = "Approved" })
      else
        gitlab.data({ { type = "info", refresh = true } }, function() end)
      end
      local choice = "A"
      vim.ui.select = function(_, _, choose)
        choose(choice)
      end
      gitlab.add_label()
      respond("/mr/label", { labels = { "A" }, message = "Added" })
      respond("/mr/info", { info = vim.deepcopy(info) })
      assert.same({ "A" }, state.INFO.labels)
      choice = "B"
      gitlab.add_label()
      assert.same({ "A", "B" }, take("/mr/label").body.labels)
    end)
  end

  it("keeps a pre-conflict data response from unlocking label replacements", function()
    state.LABELS = { { Name = "B", Color = "#ffffff" } }
    vim.ui.select = function(_, _, choose)
      choose("B")
    end
    gitlab.summary()
    wait_for_popup()
    local first = take("/mr/info")
    local received
    gitlab.data({ { type = "info", refresh = true } }, function(data)
      received = data.info.labels
    end)
    local late = take("/mr/info")
    gitlab.approve()
    respond("/mr/approve", { message = "Approved" })
    first.success({ info = vim.deepcopy(info) })
    local remote = vim.tbl_extend("force", info, { labels = { "A" } })
    respond("/mr/info", { info = remote })
    local retry = take("/mr/info")
    late.success({ info = vim.deepcopy(info) })
    gitlab.add_label()
    for _, request in ipairs(requests) do
      assert.is_not.equal("/mr/label", request.endpoint)
    end
    retry.success({ info = vim.deepcopy(remote) })
    gitlab.add_label()
    assert.same({ "A", "B" }, take("/mr/label").body.labels)
    if not received then
      respond("/mr/info", { info = remote })
    end
    assert.same({ "A" }, received)
  end)

  for _, outcome in ipairs({ "failure", "unchanged", "changed" }) do
    it("protects the draft during an approval conflict and after recheck: " .. outcome, function()
      gitlab.summary()
      wait_for_popup()
      gitlab.approve()
      respond("/mr/approve", { message = "Approved" })
      respond("/mr/info", { info = vim.deepcopy(info) })
      local remote = vim.tbl_extend("force", info, { description = "Remote edit" })
      respond("/mr/info", { info = remote })
      vim.api.nvim_buf_set_lines(summary.title_bufnr, 0, -1, false, { "My draft" })
      submit()
      assert.is_nil(submitted)
      assert.equals("My draft", title())
      if outcome == "failure" then
        fail("/mr/info")
      else
        respond("/mr/info", { info = outcome == "changed" and remote or vim.deepcopy(info) })
      end
      submit()
      if outcome == "unchanged" then
        assert.equals("My draft", submitted.title)
      else
        assert.is_nil(submitted)
        assert.equals("My draft", title())
      end
    end)
  end

  it("keeps a confirmed removal when a late read saw the intermediate label list", function()
    state.LABELS = { { Name = "A", Color = "#ffffff" }, { Name = "B", Color = "#ffffff" } }
    local choice = "A"
    vim.ui.select = function(_, _, choose)
      choose(choice)
    end
    gitlab.add_label()
    gitlab.data({ { type = "info", refresh = true } }, function() end)
    respond("/mr/label", { labels = { "A" }, message = "Added" })
    local intermediate = vim.deepcopy(state.INFO)
    gitlab.delete_label()
    respond("/mr/label", { labels = {}, message = "Removed" })
    respond("/mr/info", { info = intermediate })
    choice = "B"
    gitlab.add_label()
    assert.same({ "B" }, take("/mr/label").body.labels)
  end)

  it("rechecks a late summary that saw a remote description edit after approval", function()
    gitlab.summary()
    wait_for_popup()
    local late = take("/mr/info")
    gitlab.approve()
    respond("/mr/approve", { message = "Approved" })
    respond("/mr/info", { info = vim.deepcopy(info) })
    local remote =
      vim.tbl_extend("force", info, { description = "Remote edit", updated_at = "2026-01-02T00:00:00.000Z" })
    late.success({ info = remote })
    vim.api.nvim_buf_set_lines(summary.title_bufnr, 0, -1, false, { "My draft" })
    submit()
    assert.is_nil(submitted)
    assert.equals("My draft", title())
    respond("/mr/info", { info = remote })
    submit()
    assert.equals("My draft", submitted.title)
    assert.equals("Remote edit", vim.trim(submitted.description))
  end)

  it("blocks label replacement until a conflicting earlier request is rechecked", function()
    state.LABELS = { { Name = "B", Color = "#ffffff" } }
    vim.ui.select = function(_, _, choose)
      choose("B")
    end
    gitlab.summary()
    wait_for_popup()
    local late = take("/mr/info")
    gitlab.data({ { type = "info", refresh = true } }, function() end)
    respond("/mr/info", { info = vim.deepcopy(info) })
    local remote = vim.tbl_extend("force", info, { labels = { "A" } })
    late.success({ info = remote })
    gitlab.add_label()
    for _, request in ipairs(requests) do
      assert.is_not.equal("/mr/label", request.endpoint)
    end
    respond("/mr/info", { info = remote })
    gitlab.add_label()
    assert.same({ "A", "B" }, take("/mr/label").body.labels)
  end)

  it("does not recheck a late summary when only a confirmed PUT explains the difference", function()
    state.LABELS = { { Name = "A", Color = "#ffffff" } }
    vim.ui.select = function(_, _, choose)
      choose("A")
    end
    gitlab.add_label()
    gitlab.summary()
    wait_for_popup()
    local late = take("/mr/info")
    gitlab.data({ { type = "info", refresh = true } }, function() end)
    respond("/mr/info", { info = vim.deepcopy(info) })
    respond("/mr/label", { labels = { "A" }, message = "Added" })
    late.success({ info = vim.deepcopy(info) })
    assert.same({ "A" }, state.INFO.labels)
    for _, request in ipairs(requests) do
      assert.is_not.equal("/mr/info", request.endpoint)
    end
    submit()
    assert.equals("Cached", submitted.title)
  end)

  it("keeps the newer revoke status when the older summary returns matching editable fields", function()
    gitlab.summary()
    wait_for_popup()
    local late = take("/mr/info")
    gitlab.revoke()
    respond("/mr/revoke", { message = "Revoked" })
    respond("/mr/info", { info = vim.tbl_extend("force", info, { detailed_merge_status = "not_approved" }) })
    late.success({ info = vim.tbl_extend("force", info, { detailed_merge_status = "mergeable" }) })
    assert.equals("not_approved", state.INFO.detailed_merge_status)
    assert.matches("not_approved", details())
    submit()
    assert.equals("Cached", submitted.title)
  end)

  it("reports a rejected metadata PUT for the original MR after switching sessions", function()
    state.LABELS = { { Name = "A", Color = "#ffffff" } }
    vim.ui.select = function(_, _, choose)
      choose("A")
    end
    gitlab.add_label()
    state.clear_data()
    state.INFO = { id = 43, labels = { "B" } }
    local messages = {}
    u.notify = function(message, level)
      if level == vim.log.levels.ERROR then
        table.insert(messages, message)
      end
    end
    take("/mr/label").failure({ message = "Rejected", error = "403" })
    assert.same({ "B" }, state.INFO.labels)
    assert.equals(1, #messages)
    assert.matches("42", messages[1])
    assert.matches("label", messages[1])
    assert.matches("403", messages[1])
  end)

  it("allows only one replacement per collection until its PUT settles", function()
    state.LABELS = { { Name = "A", Color = "#ffffff" }, { Name = "B", Color = "#ffffff" } }
    local choice = "A"
    vim.ui.select = function(_, _, cb)
      cb(choice)
    end
    gitlab.add_label()
    choice = "B"
    gitlab.add_label()
    assert.equals(1, #requests)
    respond("/mr/label", { message = "Added", labels = { "A" } })
    gitlab.add_label()
    assert.same({ "A", "B" }, take("/mr/label").body.labels)
  end)

  it("removes only the selected label from a refreshed list", function()
    info.labels = { "A" }
    local choose
    vim.ui.select = function(_, _, cb)
      choose = cb
    end
    gitlab.delete_label()
    state.INFO.labels = { "A", "B" }
    choose("A")
    assert.same({ "B" }, take("/mr/label").body.labels)
    assert.same({ "A", "B" }, state.INFO.labels)
  end)

  -- An error from either HTTP hop leaves the actual GitLab collection unknown.
  matrix("replacement safety", {
    { "label", "reviewer", "assignee" },
    { "empty", "missing field", "unexpected EOF", "403" },
    { "applied", "not applied", "recovery failed" },
  }, function(kind, failure, outcome)
    local field, endpoint = kind .. "s", "/mr/" .. kind
    local x, a, b = { id = 1, name = "X" }, { id = 2, name = "A" }, { id = 3, name = "B" }
    state.PROJECT_MEMBERS = { x, a, b }
    state.LABELS = { { Name = "A", Color = "#ffffff" }, { Name = "B", Color = "#ffffff" } }
    if kind == "label" then
      x, a, b = "X", "A", "B"
    end
    info[field] = { x }
    local choice, diagnostic = a, nil
    vim.ui.select = function(_, _, choose)
      choose(choice)
    end
    u.notify = function(message, level)
      if level == vim.log.levels.ERROR then
        diagnostic = message
      end
    end
    local add = gitlab["add_" .. kind]
    local function refresh()
      gitlab.data({ { type = "info", refresh = true } }, function() end)
      return take("/mr/info")
    end
    local old = refresh()
    add()
    local put = take(endpoint)
    if failure == "empty" then
      put.failure()
    elseif failure == "missing field" then
      put.success({ message = "Incomplete" })
    else
      put.failure({ message = "Could not modify " .. field, error = failure })
      assert.matches(failure, diagnostic)
    end
    assert.is_string(diagnostic)
    assert.equals(1, #requests)
    local recovery = take("/mr/info")
    choice = b
    old.success({ info = vim.deepcopy(info) })
    add()
    assert.equals(0, #requests)
    if outcome == "recovery failed" then
      recovery.failure()
      add()
      assert.equals(0, #requests)
      recovery = refresh()
    end
    local applied = outcome ~= "not applied"
    local remote = vim.deepcopy(info)
    remote[field] = applied and { x, a } or { x }
    recovery.success({ info = remote })
    if outcome == "applied" then
      -- The old read replaced INFO during recovery. Conflicting snapshots
      -- require one more read, and must not unlock the field in between.
      local retry = take("/mr/info")
      add()
      assert.equals(0, #requests)
      retry.success({ info = vim.deepcopy(remote) })
    end
    add()
    local body = take(endpoint).body
    if kind == "label" then
      assert.same(applied and { "X", "A", "B" } or { "X", "B" }, body.labels)
    else
      assert.same(applied and { 1, 2, 3 } or { 1, 3 }, body.ids)
    end
  end)

  matrix("client PUT recovery", { { "empty", "proxy error", "invalid JSON" } }, function(response)
    info.labels = { "X" }
    state.LABELS = { { Name = "A", Color = "#ffffff" }, { Name = "B", Color = "#ffffff" } }
    local choice = "A"
    vim.ui.select = function(_, _, choose)
      choose(choice)
    end
    local notification
    u.notify = function(message)
      notification = message
    end
    local mock = client.send_request
    client.send_request = saved.request
    local bodies = {
      empty = "",
      ["invalid JSON"] = "{",
      ["proxy error"] = vim.json.encode({ message = "Could not modify merge request labels", error = "unexpected EOF" }),
    }
    vim.system = function(_, _, done)
      done({ code = 0, signal = 0, stdout = bodies[response], stderr = "" })
    end
    gitlab.add_label()
    client.send_request = mock
    vim.system = saved.system
    assert.is_true(vim.wait(500, function()
      return notification ~= nil
    end))
    assert.matches("42", notification)
    assert.matches("label", notification)
    if response == "proxy error" then
      assert.matches("unexpected EOF", notification)
    end
    local recovery = take("/mr/info")
    choice = "B"
    gitlab.add_label()
    assert.equals(0, #requests)
    recovery.success({ info = vim.tbl_extend("force", info, { labels = { "X", "A" } }) })
    gitlab.add_label()
    assert.same({ "X", "A", "B" }, take("/mr/label").body.labels)
  end)

  it("keeps an uncertain field blocked after failed recovery and a pre-failure INFO", function()
    state.LABELS = { { Name = "A", Color = "#ffffff" } }
    vim.ui.select = function(_, _, choose)
      choose("A")
    end
    gitlab.data({ { type = "info", refresh = true } }, function() end)
    local old = take("/mr/info")
    gitlab.add_label()
    fail("/mr/label")
    fail("/mr/info")
    old.success({ info = vim.deepcopy(info) })
    gitlab.add_label()
    assert.equals(0, #requests)
    gitlab.data({ { type = "info", refresh = true } }, function() end)
    respond("/mr/info", { info = vim.deepcopy(info) })
    gitlab.add_label()
    assert.same({ "A" }, take("/mr/label").body.labels)
  end)

  it("assigns only the author without changing reviewers or repeating a pending write", function()
    info.iid, info.author.id = 7, 1
    info.assignees = { info.author, { id = 2 } }
    info.reviewers = { { id = 3 } }
    local function assign()
      gitlab.assign_to_author()
      respond("/mr/info", { info = vim.deepcopy(info) })
    end
    assign()
    local update = take("/mr/assignee")
    assert.same({ ids = { 1 } }, update.body)
    assert.equals(2, #state.INFO.assignees)
    assign()
    assert.same({}, requests)
    update.success({ assignees = { info.author } })
    assert.same({ info.author }, state.INFO.assignees)
    assert.same({ { id = 3 } }, state.INFO.reviewers)
    assert.same({}, requests)
  end)

  it("refreshes the open summary without writing when the author is now the only assignee", function()
    state.settings.info.fields = { "assignees" }
    info.author.id, info.author.name = 1, "Alice"
    info.assignees = { { id = 2, name = "Bob" } }
    open_verified()
    assert.matches("Bob", details())

    local fresh = vim.deepcopy(info)
    fresh.assignees = { fresh.author }
    gitlab.assign_to_author()
    respond("/mr/info", { info = fresh })
    assert.same({}, requests)
    assert.matches("Alice", details())
    assert.not_matches("Bob", details())
  end)

  local function capture_notification_levels()
    local levels = {}
    u.notify = function(_, level)
      table.insert(levels, level)
    end
    return levels
  end

  for _, invalid in ipairs({ "missing ID", "null author" }) do
    it("warns without assigning for a " .. invalid, function()
      local levels = capture_notification_levels()
      if invalid == "null author" then
        info.author = vim.NIL
      end
      gitlab.assign_to_author()
      respond("/mr/info", { info = vim.deepcopy(info) })
      assert.same({ vim.log.levels.WARN }, levels)
      assert.same({}, requests)
    end)
  end

  it("opens the summary after a null author and displays the author once refreshed", function()
    state.settings.info.fields = { "author" }
    info.author.id = 1
    local missing = vim.deepcopy(info)
    missing.author = vim.NIL
    gitlab.assign_to_author()
    respond("/mr/info", { info = missing })
    assert.same({}, requests)

    gitlab.summary()
    wait_for_popup()
    assert.matches("Unavailable", details())
    respond("/mr/info", { info = vim.deepcopy(info) })
    assert.matches("@a %(A%)", details())
    assert.not_matches("Unavailable", details())
  end)

  for _, case in ipairs({
    { name = "someone other than the author", assignees = { { id = 3 } } },
    { name = "the author and another assignee", assignees = { { id = 1 }, { id = 3 } } },
  }) do
    it("warns and keeps the actual assignees when GitLab returns " .. case.name, function()
      local levels = capture_notification_levels()
      info.iid, info.author.id = 7, 1
      info.assignees = { { id = 2 } }
      gitlab.assign_to_author()
      respond("/mr/info", { info = vim.deepcopy(info) })
      local update = take("/mr/assignee")
      assert.same({ ids = { 1 } }, update.body)
      update.success({ assignees = vim.deepcopy(case.assignees) })
      assert.same(case.assignees, state.INFO.assignees)
      assert.same({ vim.log.levels.WARN }, levels)
      assert.same({}, requests)
    end)
  end

  it("applies member changes to the latest list and ignores late mutation replies", function()
    local a, b, c = { id = 1, name = "A" }, { id = 2, name = "B" }, { id = 3, name = "C" }
    state.PROJECT_MEMBERS = { a, b, c }
    info.assignees = { a }
    local choose
    vim.ui.select = function(_, _, cb)
      choose = cb
    end
    gitlab.add_reviewer()
    state.INFO.reviewers = { a }
    choose(b)
    local add = take("/mr/reviewer")
    assert.same({ 1, 2 }, add.body.ids)
    gitlab.delete_assignee()
    state.INFO.assignees = { a, c }
    choose(a)
    assert.same({ 3 }, take("/mr/assignee").body.ids)
    state.clear_data()
    state.INFO = { id = 43, reviewers = {} }
    add.success({ message = "Added", reviewers = { a, b } })
    assert.same({}, state.INFO.reviewers)
  end)

  it("keeps label and member updates newer than the background snapshot", function()
    state.LABELS = { { Name = "A", Color = "#ffffff" }, { Name = "B", Color = "#ffffff" } }
    local before = vim.deepcopy(info)
    vim.ui.select = function(_, _, choose)
      choose("A")
    end
    gitlab.add_label()
    gitlab.summary()
    wait_for_popup()
    respond("/mr/label", { labels = { "A" }, message = "Added" })
    state.INFO.reviewers = { { id = 1, name = "Reviewer" } }
    state.INFO.assignees = { { id = 2, name = "Assignee" } }
    respond("/mr/info", { info = before })
    assert.same({ "A" }, state.INFO.labels)
    assert.equals(1, state.INFO.reviewers[1].id)
    assert.equals(2, state.INFO.assignees[1].id)
    vim.ui.select = function(_, _, choose)
      choose("B")
    end
    gitlab.add_label()
    assert.same({ "A", "B" }, take("/mr/label").body.labels)
  end)

  local checks = { { identifier = "CI_MUST_PASS", status = "SUCCESS" } }
  local function revoke_and_refresh()
    gitlab.revoke()
    respond("/mr/revoke", { message = "Revoked" })
    respond("/mr/info/mergeability", { mergeability_checks = { { identifier = "NOT_APPROVED", status = "FAILED" } } })
    respond("/mr/info", { info = vim.deepcopy(info) })
  end

  for _, outcome in ipairs({ "success", "failure" }) do
    it("ignores late checks " .. outcome .. " after revoking approval", function()
      gitlab.summary()
      wait_for_popup()
      respond("/mr/info", { info = info })
      local late = take("/mr/info/mergeability")
      revoke_and_refresh()
      if outcome == "success" then
        late.success({ mergeability_checks = checks })
      else
        late.failure()
      end
      assert.equals("FAILED", state.MERGEABILITY[1].status)
      assert.matches("❌", details())
    end)
  end

  -- The latest successful read owns the cache. A popup refresh also sets
  -- the minimum request whose result can be displayed by that popup.
  matrix("checks response", {
    { "summary", "data", "rebase" },
    { "missing", "null", "object", "null entry", "missing status", "empty identifier", "empty", "conflict" },
  }, function(caller, response)
    local replies = {
      missing = {},
      null = { mergeability_checks = vim.NIL },
      object = { mergeability_checks = vim.empty_dict() },
      ["null entry"] = { mergeability_checks = { vim.NIL } },
      ["missing status"] = { mergeability_checks = { { identifier = "CONFLICT" } } },
      ["empty identifier"] = { mergeability_checks = { { identifier = "", status = "FAILED" } } },
      empty = { mergeability_checks = {} },
      conflict = { mergeability_checks = { { identifier = "CONFLICT", status = "FAILED" } } },
    }
    local valid = response == "empty" or response == "conflict"
    local result, notification
    state.MERGEABILITY = vim.deepcopy(checks)
    if caller == "summary" then
      gitlab.summary()
      wait_for_popup()
      respond("/mr/info", { info = info })
    elseif caller == "data" then
      gitlab.data({ { type = "mergeability", refresh = true } }, function(data)
        result = data.mergeability
      end)
    else
      require("gitlab.git").has_clean_tree = function()
        return true
      end
      gitlab.rebase()
    end
    u.notify = function(message)
      notification = message
    end
    respond("/mr/info/mergeability", replies[response])
    local expected = valid and replies[response].mergeability_checks or checks
    assert.same(expected, state.MERGEABILITY)
    if not valid then
      assert.matches("mergeability checks", notification)
    end
    if caller == "summary" then
      assert.is_nil(details():find("Loading"))
      assert.equals(not valid, details():find("Unavailable") ~= nil)
    elseif caller == "data" then
      assert.same(valid and expected or nil, result)
    else
      if response == "empty" then
        take("/mr/rebase")
      end
      assert.equals(0, #requests)
    end
  end)

  matrix("cold rebase", { { "ready", "dirty", "restarted", "INFO failed" } }, function(outcome)
    state.INFO = nil
    require("gitlab.git").has_clean_tree = function()
      return outcome ~= "dirty"
    end
    gitlab.rebase()
    if outcome == "INFO failed" then
      fail("/mr/info")
    else
      respond("/mr/info", { info = info })
      if outcome == "restarted" then
        state.clear_data()
        state.INFO = info
      end
      respond("/mr/info/mergeability", { mergeability_checks = {} })
      if outcome == "ready" then
        take("/mr/rebase")
      end
    end
    assert.equals(0, #requests)
  end)

  matrix("rebase checks ordering", {
    { "summary", "data" },
    { "rebase first", "reader first" },
    { "rebase returns first", "reader returns first" },
    { "SUCCESS", "FAILED" },
    { "SUCCESS", "FAILED" },
  }, function(reader, start, finish, own, other)
    require("gitlab.git").has_clean_tree = function()
      return true
    end
    local calls, received = 0, nil
    local function start_reader()
      if reader == "summary" then
        gitlab.summary()
        wait_for_popup()
        respond("/mr/info", { info = vim.deepcopy(info) })
      else
        gitlab.data({ { type = "mergeability", refresh = true } }, function(data)
          calls = calls + 1
          received = data.mergeability[1].status
        end)
      end
      return take("/mr/info/mergeability")
    end
    local reader_request
    if start == "reader first" then
      reader_request = start_reader()
    end
    gitlab.rebase({ skip_ci = true })
    local rebase_request = take("/mr/info/mergeability")
    if start == "rebase first" then
      reader_request = start_reader()
    end
    local function reply(request, status)
      request.success({ mergeability_checks = { { identifier = "CONFLICT", status = status } } })
    end
    if finish == "reader returns first" then
      reply(reader_request, other)
      assert.equals(0, #requests)
      reply(rebase_request, own)
    else
      reply(rebase_request, own)
      reply(reader_request, other)
    end
    -- A newer result available at the time of the POST may veto, never authorize, a rebase.
    local newer = start == "rebase first" and finish == "reader returns first"
    if own == "SUCCESS" and not (newer and other == "FAILED") then
      assert.is_true(take("/mr/rebase").body.skip_ci)
    end
    assert.equals(0, #requests)
    assert.equals(reader == "data" and 1 or 0, calls)
    local latest = start == "rebase first" and other or own
    assert.equals(latest, state.MERGEABILITY[1].status)
    if reader == "summary" then
      assert.matches(latest == "SUCCESS" and "✅" or "❌", details())
    else
      local superseded = start == "reader first" and finish == "rebase returns first"
      assert.equals(superseded and own or other, received)
    end
  end)

  matrix("rebase force", { { "default", "force" }, { "NEED_REBASE", "CONFLICT" } }, function(mode, identifier)
    require("gitlab.git").has_clean_tree = function()
      return true
    end
    gitlab.rebase({ force = mode == "force" })
    local own = take("/mr/info/mergeability")
    gitlab.data({ { type = "mergeability", refresh = true } }, function() end)
    respond("/mr/info/mergeability", { mergeability_checks = {} })
    local status = identifier == "NEED_REBASE" and "SUCCESS" or "FAILED"
    own.success({ mergeability_checks = { { identifier = identifier, status = status } } })
    if mode == "force" and identifier == "NEED_REBASE" then
      take("/mr/rebase")
    end
    assert.equals(0, #requests)
  end)

  matrix("checks ordering and display", {
    { "summary first", "data first" },
    { "summary returns first", "data returns first" },
    { "summary succeeds", "summary fails" },
    { "data succeeds", "data fails" },
    { "INFO early", "INFO late" },
  }, function(start, finish, summary_result, data_result, redraw)
    local received, calls = nil, 0
    local function fetch_data()
      gitlab.data({ { type = "mergeability", refresh = true } }, function(data)
        calls = calls + 1
        received = data.mergeability[1].status
      end)
      return take("/mr/info/mergeability")
    end
    local summary_first = start == "summary first"
    local data_request
    if not summary_first then
      data_request = fetch_data()
    end
    gitlab.summary()
    wait_for_popup()
    local popup_request = take("/mr/info/mergeability")
    if summary_first then
      data_request = fetch_data()
    end
    if redraw == "INFO early" then
      respond("/mr/info", { info = vim.deepcopy(info) })
    end
    local popup_ok, data_ok = summary_result == "summary succeeds", data_result == "data succeeds"
    local function complete(request, ok, status)
      if ok then
        request.success({ mergeability_checks = { { identifier = "NOT_APPROVED", status = status } } })
      else
        request.failure({ message = "Failed", error = "timeout" })
      end
    end
    local function popup_reply()
      complete(popup_request, popup_ok, "SUCCESS")
    end
    local function data_reply()
      complete(data_request, data_ok, "FAILED")
    end
    if finish == "summary returns first" then
      popup_reply()
      data_reply()
    else
      data_reply()
      if not summary_first then
        assert.matches("Loading", details())
      end
      popup_reply()
    end
    local expected = summary_first and data_ok and "❌" or popup_ok and "✅" or "Unavailable"
    assert.matches(expected, details())
    if redraw == "INFO late" then
      respond("/mr/info", { info = vim.deepcopy(info) })
      assert.matches(expected, details())
    end
    if popup_ok or data_ok then
      local cache = data_ok and (summary_first or not popup_ok) and "FAILED" or "SUCCESS"
      assert.equals(cache, state.MERGEABILITY[1].status)
    else
      assert.same({}, state.MERGEABILITY)
    end
    assert.equals(data_ok and 1 or 0, calls)
    if data_ok then
      local stale = not summary_first and popup_ok and finish == "summary returns first"
      assert.equals(stale and "SUCCESS" or "FAILED", received)
    else
      assert.is_nil(received)
    end
  end)

  it("clears unavailable checks on a successful approval refresh", function()
    gitlab.summary()
    wait_for_popup()
    respond("/mr/info", { info = info })
    fail("/mr/info/mergeability")
    assert.matches("Unavailable", details())
    revoke_and_refresh()
    assert.matches("❌", details())
  end)

  it("distinguishes pending and unavailable checks from cached success", function()
    state.MERGEABILITY = checks
    gitlab.summary()
    wait_for_popup()
    assert.matches("Loading", details())
    assert.is_nil(details():find("✅"))
    respond("/mr/info", { info = info })
    fail("/mr/info/mergeability")
    assert.matches("Unavailable", details())
    assert.is_nil(details():find("✅"))
  end)

  it("reports mergeability API errors while marking checks unavailable", function()
    local notification
    u.notify = function(message)
      notification = message
    end
    gitlab.summary()
    wait_for_popup()
    take("/mr/info/mergeability").failure({ message = "Checks failed", error = "timeout" })
    assert.matches("Unavailable", details())
    assert.matches("timeout", notification)
  end)

  it("keeps nonempty details and draft when info arrives last", function()
    state.LABELS = nil
    gitlab.summary()
    wait_for_popup()
    vim.api.nvim_buf_set_lines(summary.title_bufnr, 0, -1, false, { "Draft" })
    respond("/mr/label", { labels = { { Name = "Feature", Color = "#abcdef" } } })
    respond("/mr/info/mergeability", { mergeability_checks = checks })
    respond("/mr/info", { info = vim.tbl_extend("force", info, { labels = { "Feature" } }) })
    assert.matches("✅", details())
    assert.matches("Feature", details())
    assert.equals("Feature", state.LABELS[1].Name)
    assert.equals("Draft", title())
  end)

  it("shows review data while all three requests are pending and preserves independent edits", function()
    state.LABELS, state.MERGEABILITY = nil, nil
    gitlab.summary()
    wait_for_popup()
    assert.equals(3, #requests)
    vim.api.nvim_buf_set_lines(summary.description_bufnr, 0, -1, false, { "My edit" })
    submit()
    assert.is_nil(submitted)
    respond("/mr/info", { info = vim.tbl_extend("force", info, { title = "Updated" }) })
    respond("/mr/info/mergeability", { mergeability_checks = {} })
    respond("/mr/label", { labels = {} })
    assert.equals("Updated", title())
    submit()
    assert.same({ title = "Updated", description = "My edit" }, submitted)
  end)

  it("keeps conflicting drafts open and blocks submission", function()
    gitlab.summary()
    wait_for_popup()
    vim.api.nvim_buf_set_lines(summary.title_bufnr, 0, -1, false, { "Draft" })
    respond("/mr/info", { info = vim.tbl_extend("force", info, { title = "Remote" }) })
    submit()
    assert.is_nil(submitted)
    assert.equals("Draft", title())
  end)

  it("ignores late replies after reopening or changing MR", function()
    gitlab.summary()
    wait_for_popup()
    gitlab.summary()
    gitlab.summary()
    wait_for_popup()
    respond("/mr/info", { info = vim.tbl_extend("force", info, { title = "Obsolete" }) })
    respond("/mr/info/mergeability", { mergeability_checks = { {} } })
    assert.equals("Cached", title())
    assert.same({}, state.MERGEABILITY)
    state.clear_data()
    state.INFO = { id = 43 }
    respond("/mr/info", { info = info })
    respond("/mr/info/mergeability", { mergeability_checks = { {} } })
    assert.equals(43, state.INFO.id)
    assert.is_nil(state.MERGEABILITY)
    submit()
    assert.is_nil(submitted)
  end)
end)
