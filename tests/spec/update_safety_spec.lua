-- Regression tests for update/version-switch safety: dirty-tree detection, stash handling,
-- rollback preserving local changes, and versioned-mode update checks.
local Git = require("updater.git")
local Config = require("updater.config")
local Status = require("updater.status")

local function sh(dir, cmd)
  local out = vim.fn.system("cd " .. vim.fn.shellescape(dir) .. " && " .. cmd .. " 2>&1")
  assert(vim.v.shell_error == 0, "command failed: " .. cmd .. "\n" .. out)
  return vim.trim(out)
end

local function write(path, content)
  local f = assert(io.open(path, "w"))
  f:write(content)
  f:close()
end

local function read(path)
  local f = io.open(path, "r")
  if not f then
    return nil
  end
  local c = f:read("*a")
  f:close()
  return c
end

local function make_config(repo_path, overrides)
  return vim.tbl_deep_extend("force", {
    repo_path = repo_path,
    main_branch = "main",
    log_count = 15,
    version_tag_pattern = "v*",
    versioned_releases_only = false,
    timeouts = { fetch = 30, pull = 30, merge = 30, log = 15, status = 10, default = 20 },
    keymap = { open = "<leader>e" },
    git = { rebase = true, autostash = true },
    notify = {
      timeout = { title = "Timeout" },
      error = { title = "Error", message = "Error checking for updates" },
      updated = { title = "Updated" },
      outdated = { title = "Outdated", message = "Updates available!" },
      up_to_date = { title = "Up to date", message = "Your dotfiles are up to date!" },
    },
  }, overrides or {})
end

-- Creates <root>/origin.git (bare), <root>/work (the "dotfiles" clone) and <root>/other (a second
-- clone used to push upstream changes). Returns paths.
local function setup_repos()
  local root = test_helpers.create_temp_dir()
  local origin = root .. "/origin.git"
  local work = root .. "/work"
  local other = root .. "/other"
  sh(root, "git init -q --bare -b main origin.git")
  sh(root, "git clone -q origin.git work")
  sh(work, "git config user.email t@t && git config user.name t && git config commit.gpgsign false")
  write(work .. "/init.lua", "one\n")
  write(work .. "/lazy-lock.json", "{}\n")
  sh(work, "git add . && git commit -qm init && git push -q origin main")
  sh(root, "git clone -q origin.git other")
  sh(other, "git config user.email t@t && git config user.name t && git config commit.gpgsign false")
  return { root = root, origin = origin, work = work, other = other }
end

local function wait_result(fn)
  local result
  fn(function(...)
    result = { ... }
  end)
  assert(
    test_helpers.wait_for(function()
      return result ~= nil
    end, 15000),
    "timed out waiting for async result"
  )
  return unpack(result)
end

describe("update safety", function()
  local repos, notify_capture

  before_each(function()
    repos = setup_repos()
    Config._reset(make_config(repos.work))
    Git.clear_validation_cache()
    notify_capture = test_helpers.capture_notifications()
  end)

  after_each(function()
    notify_capture.restore()
    Config._reset(nil)
    test_helpers.cleanup_temp_dir(repos.root)
  end)

  describe("has_uncommitted_changes", function()
    it("detects a worktree-only modification listed first (' M file')", function()
      write(repos.work .. "/init.lua", "changed\n")
      local has_changes, err = wait_result(Git.has_uncommitted_changes)
      assert.is_nil(err)
      assert.is_true(has_changes)
    end)

    it("detects a real change even when the only other change is a lockfile", function()
      write(repos.work .. "/init.lua", "changed\n")
      write(repos.work .. "/lazy-lock.json", '{"x":1}\n')
      local has_changes = wait_result(Git.has_uncommitted_changes)
      assert.is_true(has_changes)
      -- The lockfile must not have been discarded when the check blocks
      assert.equals('{"x":1}\n', read(repos.work .. "/lazy-lock.json"))
    end)

    it("discards lockfile-only changes and reports clean", function()
      write(repos.work .. "/lazy-lock.json", '{"x":1}\n')
      local has_changes = wait_result(Git.has_uncommitted_changes)
      assert.is_false(has_changes)
      assert.equals("{}\n", read(repos.work .. "/lazy-lock.json"))
    end)

    it("reports clean for a clean tree", function()
      local has_changes = wait_result(Git.has_uncommitted_changes)
      assert.is_false(has_changes)
    end)
  end)

  describe("update_repo on a non-main branch", function()
    before_each(function()
      sh(repos.work, "git checkout -q -b feature")
      write(repos.other .. "/upstream.lua", "upstream\n")
      sh(repos.other, "git add . && git commit -qm upstream && git push -q origin main")
    end)

    it("does not pop an unrelated older stash when only untracked files exist", function()
      write(repos.work .. "/stashed.txt", "older user stash\n")
      sh(repos.work, "git add stashed.txt && git stash push -q -m older-user-stash")
      write(repos.work .. "/untracked.txt", "untracked\n")

      local ok, msg = wait_result(Git.update_repo)
      assert.is_true(ok, msg)

      -- The user's older stash is untouched and was not applied
      assert.truthy(sh(repos.work, "git stash list"):match("older%-user%-stash"))
      assert.is_nil(read(repos.work .. "/stashed.txt"))
      -- Untracked file survived and the merge happened
      assert.equals("untracked\n", read(repos.work .. "/untracked.txt"))
      assert.equals("upstream\n", read(repos.work .. "/upstream.lua"))
      assert.is_falsy(sh(repos.work, "git stash list"):match("updater%-auto%-stash"))
    end)

    it("restores local changes after a failed merge is rolled back", function()
      -- Make the merge conflict: both sides change init.lua
      write(repos.other .. "/init.lua", "upstream change\n")
      sh(repos.other, "git commit -qam conflict && git push -q origin main")
      write(repos.work .. "/init.lua", "feature change\n")
      sh(repos.work, "git commit -qam feature")
      local head_before = sh(repos.work, "git rev-parse HEAD")
      write(repos.work .. "/notes.txt", "local untracked\n")
      write(repos.work .. "/lazy-lock.json", '{"dirty":true}\n')

      local ok = wait_result(Git.update_repo)
      assert.is_false(ok)

      assert.equals(head_before, sh(repos.work, "git rev-parse HEAD"))
      assert.equals("local untracked\n", read(repos.work .. "/notes.txt"))
      assert.equals('{"dirty":true}\n', read(repos.work .. "/lazy-lock.json"))
      assert.equals("", sh(repos.work, "git stash list"))
    end)
  end)

  describe("update_repo on main", function()
    it("keeps uncommitted changes when the pull fails and is rolled back", function()
      write(repos.other .. "/init.lua", "upstream change\n")
      sh(repos.other, "git commit -qam upstream && git push -q origin main")
      write(repos.work .. "/init.lua", "local commit\n")
      sh(repos.work, "git commit -qam local")
      local head_before = sh(repos.work, "git rev-parse HEAD")
      write(repos.work .. "/lazy-lock.json", '{"uncommitted":true}\n')

      local ok = wait_result(Git.update_repo)
      assert.is_false(ok)

      assert.equals(head_before, sh(repos.work, "git rev-parse HEAD"))
      assert.equals('{"uncommitted":true}\n', read(repos.work .. "/lazy-lock.json"))
      assert.equals("", sh(repos.work, "git stash list"))
    end)

    it("does not roll back a successful pull whose output contains 'error:'", function()
      write(repos.other .. "/error:notes.txt", "x\n")
      sh(repos.other, "git add . && git commit -qm 'add notes' && git push -q origin main")
      write(repos.work .. "/init.lua", "uncommitted edit\n")

      local ok, msg = wait_result(Git.update_repo)
      assert.is_true(ok, msg)
      assert.equals("x\n", read(repos.work .. "/error:notes.txt"))
      assert.equals("uncommitted edit\n", read(repos.work .. "/init.lua"))
      assert.equals("", sh(repos.work, "git stash list"))
    end)

    it("refuses to update a dirty tree when autostash is disabled", function()
      Config._reset(make_config(repos.work, { git = { autostash = false } }))
      write(repos.other .. "/upstream.lua", "upstream\n")
      sh(repos.other, "git add . && git commit -qm upstream && git push -q origin main")
      write(repos.work .. "/init.lua", "uncommitted edit\n")

      local ok, msg = wait_result(Git.update_repo)
      assert.is_false(ok)
      assert.truthy(msg:match("Uncommitted changes"))
      assert.equals("uncommitted edit\n", read(repos.work .. "/init.lua"))
      assert.is_nil(read(repos.work .. "/upstream.lua"))
    end)
  end)

  describe("check_updates in versioned_releases_only mode", function()
    local Updater = require("updater")

    local function run_check()
      for k in pairs(notify_capture.notifications) do
        notify_capture.notifications[k] = nil
      end
      Updater.check_updates()
      assert(
        test_helpers.wait_for(function()
          return #notify_capture.notifications > 0
        end, 15000),
        "no notification"
      )
      return notify_capture.notifications[#notify_capture.notifications]
    end

    before_each(function()
      Config._reset(make_config(repos.work, { versioned_releases_only = true }))
      sh(repos.work, "git tag v1.0.0 && git push -q origin v1.0.0")
      Status.state.needs_update = false
    end)

    it("reports up to date on the latest release even if main has unreleased commits", function()
      write(repos.other .. "/unreleased.lua", "wip\n")
      sh(repos.other, "git add . && git commit -qm wip && git push -q origin main")
      sh(repos.work, "git checkout -q v1.0.0")

      local n = run_check()
      assert.equals(vim.log.levels.INFO, n.level)
      assert.is_false(Status.state.needs_update)
    end)

    it("reports a newer release when one exists", function()
      write(repos.other .. "/feature.lua", "feature\n")
      sh(repos.other, "git pull -q && git add . && git commit -qm feature && git tag v1.1.0")
      sh(repos.other, "git push -q origin main v1.1.0")
      sh(repos.work, "git checkout -q v1.0.0")

      local n = run_check()
      assert.equals(vim.log.levels.WARN, n.level)
      assert.truthy(n.msg:match("v1%.1%.0"))
      assert.is_true(Status.state.needs_update)
    end)
  end)
end)
