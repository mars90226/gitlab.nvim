-- The linked and unlinked buffers belong to one open, not to the session, so close() owns
-- their release.

local discussions = require("gitlab.actions.discussions")
local draft_notes = require("gitlab.actions.draft_notes")
local winbar = require("gitlab.actions.discussions.winbar")
local state = require("gitlab.state")
local diagnostics = require("gitlab.indicators.diagnostics")
local NuiTree = require("nui.tree")

-- Without this precondition the deletion asserts below would also pass if open() never
-- created the buffers in the first place.
local function assert_buffers_created(linked, unlinked)
  assert.is_true(linked ~= nil and vim.api.nvim_buf_is_valid(linked), "open() created no linked buffer")
  assert.is_true(unlinked ~= nil and vim.api.nvim_buf_is_valid(unlinked), "open() created no unlinked buffer")
end

local function assert_warns_to_reopen(callback)
  local notification
  local original_notify = vim.notify
  vim.notify = function(msg, level)
    notification = { msg, level }
  end
  local ok, err = pcall(callback)
  vim.notify = original_notify

  assert.is_true(ok, tostring(err))
  assert.are.same({
    "gitlab.nvim: The view buffer was removed. Close and reopen the discussion panel with gld.",
    vim.log.levels.WARN,
  }, notification)
end

describe("actions/discussions buffers", function()
  local original_rebuild_view

  before_each(function()
    -- M.open tails into draft_notes.rebuild_view, which talks to the Go server these tests
    -- have no connection to.
    original_rebuild_view = draft_notes.rebuild_view
    draft_notes.rebuild_view = function() end
  end)

  after_each(function()
    draft_notes.rebuild_view = original_rebuild_view
    discussions.split = nil
    discussions.split_visible = false
    discussions.discussion_tree = nil
    discussions.linked_bufnr = nil
    discussions.unlinked_bufnr = nil
    winbar.cleanup_timer()
    state.DISCUSSION_DATA = nil
    vim.cmd("tabnew")
    vim.cmd("silent! tabonly")
    vim.cmd("silent! only")
  end)

  it("Deletes both buffers when the window is closed", function()
    vim.cmd("tabnew")
    discussions.open()
    local linked, unlinked = discussions.linked_bufnr, discussions.unlinked_bufnr
    assert_buffers_created(linked, unlinked)

    discussions.close()

    assert.is_false(vim.api.nvim_buf_is_valid(linked), ("linked buffer %d was not deleted"):format(linked))
    assert.is_false(vim.api.nvim_buf_is_valid(unlinked), ("unlinked buffer %d was not deleted"):format(unlinked))
  end)

  it("Rebuilds the notes tree after the linked buffer is wiped", function()
    vim.cmd("tabnew")
    discussions.open()
    local linked, unlinked = discussions.linked_bufnr, discussions.unlinked_bufnr
    assert_buffers_created(linked, unlinked)
    local previous_tree = discussions.unlinked_discussion_tree

    vim.api.nvim_set_current_win(discussions.split.winid)
    discussions.switch_view_type("notes")
    vim.api.nvim_buf_delete(linked, { force = true })
    assert.is_nil(discussions.linked_bufnr)

    discussions.rebuild_unlinked_discussion_tree()

    assert.are_not.equal(previous_tree, discussions.unlinked_discussion_tree)
    assert.is_false(vim.bo[unlinked].modifiable)
    assert.is_true(vim.bo[unlinked].readonly)
    discussions.close()
  end)

  it("Keeps the current view when the hidden discussion buffer is wiped", function()
    vim.cmd("tabnew")
    discussions.open()
    local linked, unlinked = discussions.linked_bufnr, discussions.unlinked_bufnr
    assert_buffers_created(linked, unlinked)
    local winid = discussions.split.winid
    vim.api.nvim_set_current_win(winid)
    vim.fn.maparg("c", "n", false, true).callback()
    assert.are.equal("notes", discussions.current_view_type)

    vim.cmd.bwipeout(linked)
    assert.is_nil(discussions.linked_bufnr)

    assert_warns_to_reopen(vim.fn.maparg("c", "n", false, true).callback)
    assert.are.equal("notes", discussions.current_view_type)
    assert.are.equal(unlinked, vim.api.nvim_win_get_buf(winid))
    assert.is_true(vim.wo[winid].winfixbuf)
    discussions.close()
  end)

  it("Warns before rendering a wiped discussion buffer when jumping from a diagnostic", function()
    vim.cmd("tabnew")
    local reviewer_win = vim.api.nvim_get_current_win()
    vim.diagnostic.set(diagnostics.diagnostics_namespace, vim.api.nvim_get_current_buf(), {
      { lnum = 0, col = 0, message = "Example", user_data = { discussion_id = "example" } },
    }, { signs = false })

    discussions.open()
    local linked, unlinked = discussions.linked_bufnr, discussions.unlinked_bufnr
    assert_buffers_created(linked, unlinked)
    local panel_win = discussions.split.winid
    discussions.discussion_tree = NuiTree({
      bufnr = linked,
      nodes = { NuiTree.Node({ id = "example", text = "Example" }) },
    })
    discussions.discussion_tree:render()

    vim.api.nvim_set_current_win(reviewer_win)
    discussions.move_to_discussion_tree()
    assert.are.equal(panel_win, vim.api.nvim_get_current_win())
    assert.are.equal(linked, vim.api.nvim_get_current_buf())

    discussions.switch_view_type("notes")
    vim.cmd.bwipeout(linked)
    vim.api.nvim_set_current_win(reviewer_win)

    assert_warns_to_reopen(discussions.move_to_discussion_tree)
    assert.are.equal(reviewer_win, vim.api.nvim_get_current_win())
    assert.are.equal("notes", discussions.current_view_type)
    assert.are.equal(unlinked, vim.api.nvim_win_get_buf(panel_win))
    assert.is_true(vim.wo[panel_win].winfixbuf)
    discussions.close()
  end)

  it("Leaves no buffer behind over an open/close cycle", function()
    vim.cmd("tabnew")
    discussions.open()
    local first_linked, first_unlinked = discussions.linked_bufnr, discussions.unlinked_bufnr
    assert_buffers_created(first_linked, first_unlinked)
    discussions.close()

    discussions.open()

    assert.are_not.equal(first_linked, discussions.linked_bufnr)
    assert.is_false(
      vim.api.nvim_buf_is_valid(first_linked),
      ("linked buffer %d of the first open leaked"):format(first_linked)
    )
    assert.is_false(
      vim.api.nvim_buf_is_valid(first_unlinked),
      ("unlinked buffer %d of the first open leaked"):format(first_unlinked)
    )
    discussions.close()
  end)
end)
