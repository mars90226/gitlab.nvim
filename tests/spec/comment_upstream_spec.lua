local client = require("gitlab.client")
local comment = require("gitlab.actions.comment")
local git = require("gitlab.git")
local git_async = require("gitlab.git_async")
local state = require("gitlab.state")
local reviewer = require("gitlab.reviewer")

describe("inline comment upstream check", function()
  local original_check, original_request, original_revisions, original_location
  local original_git, original_system, original_cwd, original_ahead_behind
  local original_registers, original_g
  local fixture
  local finish_check, checks, requests, layout

  before_each(function()
    original_registers = state.settings.popup.temp_registers
    original_g = vim.fn.getreginfo("g")
    state.settings.popup.temp_registers = { "g" }
    vim.fn.setreg("g", "previous")
    original_check = git_async.check_revision_up_to_date_on_remote
    original_request = client.send_request
    original_revisions = state.MR_REVISIONS
    original_location = comment.location
    original_git = { git.base_dir, git.get_current_branch, git.get_remote_branch, git.get_branch_sha }
    original_system = vim.system
    original_cwd = vim.fn.getcwd()
    original_ahead_behind = state.ahead_behind
    finish_check, checks, requests, layout = nil, 0, {}, nil
    fixture = nil

    git.base_dir = function()
      return original_cwd
    end
    git.get_current_branch = function()
      return "main"
    end
    git.get_remote_branch = function()
      return "origin/main"
    end
    git.get_branch_sha = function()
      return "head"
    end
    git_async.check_revision_up_to_date_on_remote = function(_, _, _, on_exit)
      checks = checks + 1
      finish_check = on_exit
    end
    client.send_request = function(endpoint, method, body)
      requests[#requests + 1] = { endpoint, method, body }
    end
    state.MR_REVISIONS = { { base_commit_sha = "base", start_commit_sha = "start", head_commit_sha = "head" } }
    comment.location = {
      reviewer_data = {
        file_name = "sample.txt",
        old_file_name = "sample.txt",
        start_line = 2,
        end_line = 2,
        old_sha = "base",
        new_sha = "head",
      },
      location_data = { new_line = 2 },
    }
  end)

  after_each(function()
    if layout then
      layout:unmount()
    end
    state.settings.popup.temp_registers = original_registers
    vim.fn.setreg("g", original_g)
    git_async.check_revision_up_to_date_on_remote = original_check
    git.base_dir, git.get_current_branch, git.get_remote_branch, git.get_branch_sha = unpack(original_git)
    vim.system = original_system
    vim.cmd.cd(original_cwd)
    if fixture then
      vim.fn.delete(fixture, "rf")
    end
    client.send_request = original_request
    state.MR_REVISIONS = original_revisions
    state.ahead_behind = original_ahead_behind
    comment.location = original_location
  end)

  local function open(opts)
    layout = comment.create_comment_layout(opts)
    layout:mount()
    -- Let the layout finish initializing its draft toggle.
    assert.is_true(vim.wait(1000, function()
      return vim.api.nvim_buf_get_lines(comment.draft_popup.bufnr, 0, 1, false)[1] ~= ""
    end))
    vim.api.nvim_buf_set_lines(comment.comment_popup.bufnr, 0, -1, false, { "typed comment" })
  end

  local function submit(popup)
    vim.api.nvim_set_current_win(popup.winid)
    vim.api.nvim_feedkeys(state.settings.keymaps.popup.perform_action, "xt", false)
  end

  it("keeps both submit paths open until the upstream check passes", function()
    open({ unlinked = false })
    assert.equals(1, checks)
    local editor = comment.comment_popup
    submit(editor)
    assert.equals("typed comment", vim.fn.getreg("g"))
    vim.fn.setreg("g", "previous")
    submit(comment.draft_popup)
    assert.equals("typed comment", vim.fn.getreg("g"))
    assert.same({}, requests)
    assert.equals(1, checks)
    assert.same({ "typed comment" }, vim.api.nvim_buf_get_lines(editor.bufnr, 0, -1, false))

    finish_check(true)
    assert.same({}, requests)
    submit(editor)
    assert.equals(1, #requests)
    assert.equals("POST", requests[1][2])
    assert.equals("typed comment", requests[1][3].comment)
    assert.equals(2, requests[1][3].new_line)
  end)

  it("retains the text after a failed check and lets the next submit retry", function()
    open({ unlinked = false })
    local editor = comment.comment_popup
    finish_check(false)
    submit(editor)
    assert.equals("typed comment", vim.fn.getreg("g"))
    assert.equals(2, checks)
    assert.same({}, requests)
    assert.same({ "typed comment" }, vim.api.nvim_buf_get_lines(editor.bufnr, 0, -1, false))

    finish_check(true)
    submit(comment.draft_popup)
    assert.equals(1, #requests)
    assert.equals("typed comment", requests[1][3].comment)
  end)

  it("backs up the latest comment text when retrying from the draft field", function()
    open({ unlinked = false })
    finish_check(false)
    vim.api.nvim_buf_set_lines(comment.comment_popup.bufnr, 0, -1, false, { "first", "second" })
    submit(comment.draft_popup)
    assert.equals("first\nsecond", vim.fn.getreg("g"))
    assert.same({}, requests)
    assert.is_true(vim.api.nvim_win_is_valid(comment.comment_popup.winid))
  end)

  it("backs up a blocked submission without an upstream", function()
    git.get_remote_branch = function()
      return nil
    end
    open({ unlinked = false })
    submit(comment.comment_popup)
    assert.equals("typed comment", vim.fn.getreg("g"))
    assert.same({}, requests)
  end)

  it("preserves the backup on a blank submission and empty close", function()
    open({ unlinked = false })
    local editor = comment.comment_popup
    vim.api.nvim_buf_set_lines(editor.bufnr, 0, -1, false, { "  ", "\t" })
    submit(editor)
    assert.equals("previous", vim.fn.getreg("g"))
    vim.api.nvim_buf_set_lines(editor.bufnr, 0, -1, false, { "" })
    vim.cmd("quit")
    assert.equals("previous", vim.fn.getreg("g"))
  end)

  it("preserves the backup on submission and close with only Unicode whitespace", function()
    open({ unlinked = false })
    local editor = comment.comment_popup
    local spaces = vim.fn.nr2char(0x3000) .. vim.fn.nr2char(0x00A0)
    vim.api.nvim_buf_set_lines(editor.bufnr, 0, -1, false, { spaces, "\t" })
    submit(editor)
    assert.equals("previous", vim.fn.getreg("g"))
    vim.cmd("quit")
    assert.equals("previous", vim.fn.getreg("g"))
  end)

  it("discards later edits without undoing a blocked submission's backup", function()
    open({ unlinked = false })
    local editor = comment.comment_popup
    finish_check(false)
    submit(editor)
    assert.equals("typed comment", vim.fn.getreg("g"))
    vim.api.nvim_buf_set_lines(editor.bufnr, 0, -1, false, { "discarded edit" })
    local winid = editor.winid
    vim.api.nvim_feedkeys(state.settings.keymaps.popup.discard_changes, "xt", false)
    assert.is_false(vim.api.nvim_win_is_valid(winid))
    assert.equals("typed comment", vim.fn.getreg("g"))
    assert.same({ "g" }, state.settings.popup.temp_registers)
    assert.same({}, requests)
  end)

  it("saves nonblank text verbatim on close", function()
    open({ unlinked = true })
    vim.api.nvim_set_current_win(comment.comment_popup.winid)
    vim.api.nvim_buf_set_lines(comment.comment_popup.bufnr, 0, -1, false, { "  first", "last  " })
    vim.cmd("quit")
    assert.equals("  first\nlast  ", vim.fn.getreg("g"))
  end)

  it("opens and submits unlinked notes without checking the upstream", function()
    open({ unlinked = true })
    submit(comment.comment_popup)
    assert.equals(0, checks)
    assert.equals(1, #requests)
  end)

  for _, field in ipairs({ "base_commit_sha", "start_commit_sha", "head_commit_sha" }) do
    it("keeps the original inline text if the review changes " .. field, function()
      open({ unlinked = false })
      finish_check(true)
      state.MR_REVISIONS[1][field] = "updated"
      submit(comment.comment_popup)
      assert.same({}, requests)
      assert.equals("typed comment", vim.fn.getreg("g"))
      assert.is_true(vim.api.nvim_win_is_valid(comment.comment_popup.winid))
      assert.same({ "typed comment" }, vim.api.nvim_buf_get_lines(comment.comment_popup.bufnr, 0, -1, false))
    end)
  end

  describe("while Diffview refreshes its files", function()
    local original_info, original_view, original_tab, original_diff, original_changes
    local files

    before_each(function()
      original_info, original_view, original_tab = state.INFO, reviewer.diffview, reviewer.tabid
      original_diff, original_changes = git.diff_files, git.has_changes
      state.INFO = { diff_refs = { base_sha = "base", head_sha = "head" } }
      files = {
        a = { file = { path = "sample.txt", rev = { commit = "base" } } },
        b = { file = { path = "sample.txt", rev = { commit = "head" }, bufnr = vim.api.nvim_get_current_buf() } },
      }
      reviewer.tabid = vim.api.nvim_get_current_tabpage()
      reviewer.diffview = { cur_layout = files, panel = { cur_file = { path = "sample.txt", status = "M" } } }
      git.diff_files = function()
        return "@@ -0,0 +1,2 @@\n+inserted\n+target"
      end
      git.has_changes = function()
        return false
      end
    end)

    after_each(function()
      state.INFO, reviewer.diffview, reviewer.tabid = original_info, original_view, original_tab
      git.diff_files, git.has_changes = original_diff, original_changes
    end)

    it("accepts an implied local file only while the view still maps it to the reviewed range", function()
      local local_rev = { type = require("diffview.vcs.rev").RevType.LOCAL }
      files.b.file.rev = local_rev
      reviewer.diffview.right = local_rev
      reviewer.diffview.rev_arg = "base..head"
      assert.is_not_nil(comment.new_location_from_reviewer())

      reviewer.diffview.rev_arg = "base..previous"
      assert.is_nil(comment.new_location_from_reviewer())
      reviewer.diffview.rev_arg = "base..head"
      reviewer.diffview.right = { commit = "head" }
      assert.is_nil(comment.new_location_from_reviewer())
    end)

    for _, side in ipairs({ "a", "b" }) do
      it("blocks an outdated file on side " .. side .. " until the layout catches up", function()
        local revision = files[side].file.rev
        local current = revision.commit
        revision.commit = "previous"
        comment.create_comment()
        assert.is_nil(comment.location)
        assert.equals(0, checks)
        assert.same({}, requests)

        revision.commit = current
        local location = comment.new_location_from_reviewer()
        assert.equals("head", location.reviewer_data.new_sha)
        assert.equals("base", location.reviewer_data.old_sha)
      end)
    end
  end)

  it("blocks an updated checkout while both the location and MR metadata are still stale", function()
    git.get_branch_sha = function()
      return "updated"
    end
    open({ unlinked = false })
    finish_check(true)
    submit(comment.comment_popup)
    assert.same({}, requests)
    assert.equals("typed comment", vim.fn.getreg("g"))
    assert.is_true(vim.api.nvim_win_is_valid(comment.comment_popup.winid))
    assert.same({ "typed comment" }, vim.api.nvim_buf_get_lines(comment.comment_popup.bufnr, 0, -1, false))
  end)

  it("blocks a replacement location on another line of the same revision", function()
    open({ unlinked = false })
    finish_check(true)
    comment.location = vim.deepcopy(comment.location)
    comment.location.reviewer_data.start_line = 3
    comment.location.reviewer_data.end_line = 3
    comment.location.location_data.new_line = 3
    submit(comment.draft_popup)
    assert.same({}, requests)
    assert.equals("typed comment", vim.fn.getreg("g"))
    assert.is_true(vim.api.nvim_win_is_valid(comment.comment_popup.winid))
    assert.same({ "typed comment" }, vim.api.nvim_buf_get_lines(comment.comment_popup.bufnr, 0, -1, false))
  end)

  it("blocks an old location opened after checkout but before the reviewer refreshed", function()
    git.get_branch_sha = function()
      return "updated"
    end
    open({ unlinked = false })
    finish_check(true)
    state.MR_REVISIONS = { { base_commit_sha = "base", start_commit_sha = "start", head_commit_sha = "updated" } }
    submit(comment.draft_popup)
    assert.same({}, requests)
    assert.equals("typed comment", vim.fn.getreg("g"))
    assert.is_true(vim.api.nvim_win_is_valid(comment.comment_popup.winid))
  end)

  it("blocks submission after the reviewer clears its revisions", function()
    open({ unlinked = false })
    finish_check(true)
    state.MR_REVISIONS = nil
    submit(comment.comment_popup)
    assert.same({}, requests)
    assert.equals("typed comment", vim.fn.getreg("g"))
  end)

  it("accepts a refreshed revision with the same SHAs", function()
    open({ unlinked = false })
    finish_check(true)
    state.MR_REVISIONS = vim.deepcopy(state.MR_REVISIONS)
    submit(comment.comment_popup)
    assert.equals(1, #requests)
    assert.equals("head", requests[1][3].head_commit_sha)
    assert.equals(2, requests[1][3].new_line)
  end)

  it("keeps the comment open if the source branch moves after validation", function()
    open({ unlinked = false })
    finish_check(true)
    git.get_branch_sha = function()
      return "updated"
    end
    submit(comment.comment_popup)
    assert.equals("typed comment", vim.fn.getreg("g"))
    assert.same({}, requests)
    assert.same({ "typed comment" }, vim.api.nvim_buf_get_lines(comment.comment_popup.bufnr, 0, -1, false))
  end)

  local function run_git(cwd, ...)
    local command =
      { "git", "-c", "commit.gpgsign=false", "-c", "user.name=Test", "-c", "user.email=test@example.invalid" }
    vim.list_extend(command, { ... })
    local result = original_system(command, { cwd = cwd, text = true }):wait()
    assert.equals(0, result.code, result.stderr)
    return vim.trim(result.stdout)
  end

  local function open_with_two_repos()
    git.base_dir, git.get_current_branch, git.get_remote_branch, git.get_branch_sha = unpack(original_git)
    git_async.check_revision_up_to_date_on_remote = original_check
    fixture = vim.fn.tempname()
    vim.fn.mkdir(fixture, "p")
    run_git(fixture, "init", "-q", "--bare", "--initial-branch=main", "remote")
    run_git(fixture, "init", "-q", "--initial-branch=main", "source")
    local source = fixture .. "/source"
    local other = fixture .. "/other"
    run_git(source, "commit", "-q", "--allow-empty", "-m", "base")
    run_git(source, "remote", "add", "origin", fixture .. "/remote")
    run_git(source, "push", "-qu", "origin", "main")
    run_git(fixture, "clone", "-q", fixture .. "/remote", other)
    run_git(source, "commit", "-q", "--allow-empty", "-m", "ahead")
    assert.equals("1\t0", run_git(source, "rev-list", "--left-right", "--count", "main...origin/main"))
    assert.equals("0\t0", run_git(other, "rev-list", "--left-right", "--count", "main...origin/main"))

    -- Hold the real fetch result so directory changes are deterministic.
    vim.system = function(command, opts, on_exit)
      if command[1] == "git" and command[2] == "fetch" then
        return original_system(command, opts, function(result)
          vim.schedule(function()
            finish_check = function()
              on_exit(result)
            end
          end)
        end)
      end
      return original_system(command, opts, on_exit)
    end

    vim.cmd.cd(source)
    local head = run_git(source, "rev-parse", "HEAD")
    comment.location.reviewer_data.new_sha = head
    state.MR_REVISIONS[1].head_commit_sha = head
    open({ unlinked = false })
    return source, other
  end

  local function finish_fetch(expected)
    assert.is_true(
      vim.wait(3000, function()
        return finish_check ~= nil
      end),
      "fetch did not run"
    )
    state.ahead_behind = nil
    local callback = finish_check
    finish_check = nil
    callback()
    assert.is_true(
      vim.wait(3000, function()
        return state.ahead_behind ~= nil
      end),
      "upstream result was not published"
    )
    assert.same(expected, state.ahead_behind)
  end

  it("compares the original repo when the directory changes during fetch", function()
    local _, other = open_with_two_repos()
    vim.cmd.cd(other)
    finish_fetch({ 1, 0 })
    submit(comment.comment_popup)
    finish_fetch({ 1, 0 })
    assert.same({}, requests)
    assert.is_true(vim.api.nvim_win_is_valid(comment.comment_popup.winid))
  end)

  it("retries the original repo after the check fails and the directory changes", function()
    local source, other = open_with_two_repos()
    finish_fetch({ 1, 0 })
    vim.cmd.cd(other)
    submit(comment.comment_popup)
    finish_fetch({ 1, 0 })
    assert.same({}, requests)
    assert.same({ "typed comment" }, vim.api.nvim_buf_get_lines(comment.comment_popup.bufnr, 0, -1, false))

    run_git(source, "push", "-q", "origin", "main")
    submit(comment.comment_popup)
    finish_fetch({ 0, 0 })
    submit(comment.comment_popup)
    assert.equals(1, #requests)
    assert.equals("POST", requests[1][2])
    assert.equals("typed comment", requests[1][3].comment)
  end)
end)
