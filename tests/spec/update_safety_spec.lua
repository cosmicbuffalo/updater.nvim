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
  local root = _G.test_helpers.create_temp_dir()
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
    _G.test_helpers.wait_for(function()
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
    notify_capture = _G.test_helpers.capture_notifications()
  end)

  after_each(function()
    notify_capture.restore()
    Config._reset(nil)
    _G.test_helpers.cleanup_temp_dir(repos.root)
  end)

  describe("single-branch clone of a tag", function()
    local clone

    before_each(function()
      sh(repos.work, "git tag v1.0.0 && git push -q origin v1.0.0")
      sh(repos.root, "git clone -q --branch v1.0.0 --single-branch origin.git single")
      clone = repos.root .. "/single"
      sh(clone, "git config user.email t@t && git config user.name t && git config commit.gpgsign false")
      write(repos.other .. "/init.lua", "two\n")
      sh(repos.other, "git commit -qam two && git push -q origin main")
      Config._reset(make_config(clone))
    end)

    it("detects that origin/main is ahead", function()
      local status = wait_result(Git.get_repo_status)
      assert.is_false(status.error)
      assert.equals(1, status.behind)
      assert.is_false(status.up_to_date)
    end)

    it("updates to origin/main", function()
      local success, message = wait_result(Git.update_repo)
      assert.is_true(success, message)
      assert.equals("two\n", read(clone .. "/init.lua"))
    end)

    it("still succeeds in versioned mode when origin has no main_branch", function()
      Config._reset(make_config(clone, { main_branch = "missing", versioned_releases_only = true }))
      local status = wait_result(Git.get_repo_status)
      assert.is_false(status.error)
    end)
  end)

  it("reports an error when the comparison with origin/main fails", function()
    local original = Git.get_ahead_behind_count
    Git.get_ahead_behind_count = function(_, callback)
      callback(0, 0, "unknown revision")
    end
    local ok, status = pcall(wait_result, Git.get_repo_status)
    Git.get_ahead_behind_count = original
    assert.is_true(ok, status)
    assert.is_true(status.error)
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
        _G.test_helpers.wait_for(function()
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

    it("uses a constant number of processes regardless of how many releases are newer", function()
      sh(repos.other, "git pull -q")
      for i = 1, 15 do
        write(repos.other .. "/f.lua", tostring(i))
        sh(repos.other, "git add . && git commit -qm c" .. i .. " && git tag v1." .. i .. ".1")
      end
      sh(repos.other, "git push -q origin main --tags")
      sh(repos.work, "git checkout -q v1.0.0")

      local orig_system = vim.system
      local spawns = 0
      vim.system = function(...)
        spawns = spawns + 1
        return orig_system(...)
      end
      local ok, n = pcall(run_check)
      vim.system = orig_system
      assert(ok, n)

      assert.equals(vim.log.levels.WARN, n.level)
      -- repo validation, fetch, branch, ahead/behind, describe, tag list. Previously one extra
      -- `git log` per newer release, plus a second network fetch.
      assert.is_true(spawns <= 6, "spawned " .. spawns .. " processes")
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

describe("git output parsing and helpers", function()
  local repos

  before_each(function()
    repos = setup_repos()
    Config._reset(make_config(repos.work))
  end)

  after_each(function()
    Config._reset(nil)
    _G.test_helpers.cleanup_temp_dir(repos.root)
  end)

  it("parses commit subjects containing '|'", function()
    write(repos.work .. "/a.lua", "a\n")
    sh(repos.work, "git add . && git commit -qm 'fix: a | b' && git tag v1.0.0")
    local info = wait_result(function(cb)
      Git.get_tag_commit_info("v1.0.0", cb)
    end)
    assert.equals("fix: a | b", info.message)
    assert.equals("t", info.author)
  end)

  it("keeps tag descriptions containing '|' (e.g. markdown tables)", function()
    sh(repos.work, "git tag -a v1.0.0 -m 'Title' -m '| col | val |' -m 'after table'")
    local details = wait_result(function(cb)
      Git.get_release_details("v1.0.0", nil, cb)
    end)
    assert.equals("Title", details.title)
    assert.truthy(details.description:match("| col | val |", 1, true))
    assert.truthy(details.description:match("after table"))
  end)

  it("checks branch membership exactly, not by substring", function()
    sh(repos.work, "git checkout -q -b main-old")
    write(repos.work .. "/old.lua", "old\n")
    sh(repos.work, "git add . && git commit -qm old && git checkout -q main")
    local old_hash = sh(repos.work, "git rev-parse --short main-old")
    local main_hash = sh(repos.work, "git rev-parse --short main")

    local result = wait_result(function(cb)
      Git.are_commits_in_branch({ { hash = old_hash }, { hash = main_hash } }, "main", cb)
    end)
    assert.is_false(result[old_hash])
    assert.is_true(result[main_hash])
  end)
end)

describe("release header highlighting", function()
  it("highlights a dotted current tag", function()
    local UI = require("updater.ui")
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "", "  Branch: HEAD [v1.2.0]" })
    local ns = vim.api.nvim_create_namespace("updater_test_header")

    UI._highlight_release_header(buf, ns, { current_tag = "v1.2.0" })

    local found = false
    for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })) do
      local line = vim.api.nvim_buf_get_lines(buf, mark[2], mark[2] + 1, false)[1]
      if mark[4].hl_group == "FloatTitle" and line:sub(mark[3] + 1, mark[4].end_col) == "v1.2.0" then
        found = true
      end
    end
    vim.api.nvim_buf_delete(buf, { force = true })
    assert.is_true(found)
  end)
end)

describe("health GitHub API detection", function()
  local Health = require("updater.health")

  it("detects asynchronously and the sync accessor returns the cached result", function()
    Health.clear_api_cache()
    -- Must return immediately (it never blocks on `gh auth status`); whether the result is already
    -- known depends on whether gh is installed (without gh, detection completes synchronously).
    local _, known = Health.get_github_api_method()
    assert.is_boolean(known)

    local detected = wait_result(Health.detect_github_api_method)
    local cached, now_known = Health.get_github_api_method()
    assert.is_true(now_known)
    assert.equals(detected, cached)
  end)
end)

describe("refresh in versioned_releases_only mode", function()
  local repos
  local Operations = require("updater.operations")

  local function refresh_counting_fetches()
    local orig_system = vim.system
    local fetches = 0
    vim.system = function(cmd, ...)
      if type(cmd) == "table" and table.concat(cmd, " "):match("git fetch") then
        fetches = fetches + 1
      end
      return orig_system(cmd, ...)
    end
    local ok, err = pcall(wait_result, Operations.refresh_silent)
    vim.system = orig_system
    assert(ok, err)
    return fetches
  end

  before_each(function()
    repos = setup_repos()
    Config._reset(make_config(repos.work, { versioned_releases_only = true }))
    sh(repos.work, "git tag v1.0.0 && git push -q origin v1.0.0")
    write(repos.other .. "/feature.lua", "feature\n")
    sh(repos.other, "git pull -q && git add . && git commit -qm feature && git tag v1.1.0")
    sh(repos.other, "git push -q origin main v1.1.0")
    sh(repos.work, "git checkout -q v1.0.0")
    Status.state.latest_remote_release = nil
    Status.state.current_release = nil
  end)

  after_each(function()
    Config._reset(nil)
    _G.test_helpers.cleanup_temp_dir(repos.root)
  end)

  it("fetches once and sees newly pushed release tags", function()
    local fetches = refresh_counting_fetches()
    assert.equals(1, fetches)
    assert.equals("v1.0.0", Status.state.current_release)
    assert.equals("v1.1.0", Status.state.latest_remote_release)
    assert.is_true(Status.state.has_new_release)
  end)

  it("still builds release info from local tags when the fetch fails", function()
    sh(repos.work, "git remote set-url origin " .. vim.fn.shellescape(repos.root .. "/missing.git"))
    local capture = _G.test_helpers.capture_notifications()
    local ok, err = pcall(refresh_counting_fetches)
    capture.restore()
    assert(ok, err)
    assert.equals("v1.0.0", Status.state.current_release)
    assert.equals("v1.0.0", Status.state.latest_remote_release)
    assert.is_false(Status.state.needs_update)
  end)
end)
