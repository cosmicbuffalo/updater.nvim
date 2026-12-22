local Constants = require("updater.constants")
local Errors = require("updater.errors")
local Config = require("updater.config")
local M = {}

local validation_cache = {}

local function execute_command_async(cmd, timeout_key, callback)
  local config = Config.get()
  timeout_key = timeout_key or "default"
  local timeout = (config.timeouts[timeout_key] or config.timeouts.default) * 1000 -- Convert to ms

  vim.system({ "bash", "-c", cmd .. " 2>&1" }, {
    text = true,
    timeout = timeout,
  }, function(obj)
    vim.schedule(function()
      if obj.code == Constants.TIMEOUT_EXIT_CODE then
        callback(nil, "Command execution timed out after " .. (timeout / 1000) .. " seconds")
      elseif obj.code ~= 0 then
        -- stderr is redirected to stdout, so check stdout for error message
        local err_msg = vim.trim(obj.stdout or "")
        if err_msg == "" then
          err_msg = vim.trim(obj.stderr or "")
        end
        if err_msg == "" then
          err_msg = "Command failed with exit code " .. obj.code
        end
        callback(nil, err_msg)
      else
        callback(obj.stdout, nil)
      end
    end)
  end)
end

-- Execute a git command asynchronously
-- @param cmd string: The git command to execute
-- @param opts table: Options table with:
--   callback (required): function(result, err) called on completion
--   timeout_key (optional, default "default"): Key into config.timeouts
--   operation_name (optional, default "Git operation"): Name for error messages
--   trim (optional, default true): Trim surrounding whitespace from the output. Pass false when
--     leading whitespace is significant (e.g. `git status --porcelain`, whose first column may be a space)
function M.execute_command(cmd, opts)
  opts = opts or {}
  local config = Config.get()
  local repo_path = config.repo_path
  local callback = opts.callback
  local timeout_key = opts.timeout_key or "default"
  local operation_name = opts.operation_name or "Git operation"

  local cd_cmd = "cd " .. vim.fn.shellescape(repo_path) .. " && "
  local full_cmd = cd_cmd .. cmd

  execute_command_async(full_cmd, timeout_key, function(result, err)
    if err then
      if err:match("timed out") then
        Errors.notify_error(err, operation_name)
      end
      callback(nil, err)
    else
      if opts.trim == false then
        callback(result, nil)
      else
        callback(result and vim.trim(result), nil)
      end
    end
  end)
end

-- Field separator for git --format output. ASCII unit separator (0x1f) cannot appear in commit
-- subjects or tag messages in practice, unlike "|" (common in markdown tables / subjects).
local FIELD_SEP = "\31"
local LOG_FORMAT = '--format=format:"%h%x1f%s%x1f%an%x1f%ar"'

local function parse_commit_line(line)
  local parts = vim.split(line, FIELD_SEP, { plain = true })
  if #parts < 4 then
    return nil
  end

  local hash = vim.trim(parts[1] or "")
  local message = vim.trim(parts[2] or "")
  local author = vim.trim(parts[3] or "")
  local date = vim.trim(parts[4] or "")

  message = message:gsub("\r", ""):gsub("\n.*", "")
  if #message > Constants.MAX_COMMIT_MESSAGE_LENGTH then
    message = message:sub(1, Constants.MAX_COMMIT_MESSAGE_LENGTH - 3) .. "..."
  end

  if hash ~= "" then
    return {
      hash = hash,
      message = message,
      author = author,
      date = date,
    }
  end

  return nil
end

local function parse_commits_from_output(result)
  local commits = {}
  if not result then
    return commits
  end

  for line in result:gmatch("[^\r\n]+") do
    local commit = parse_commit_line(line)
    if commit then
      table.insert(commits, commit)
    end
  end
  return commits
end

function M.get_current_commit(callback)
  M.execute_command("git rev-parse HEAD", {
    timeout_key = "status",
    operation_name = "Git status check",
    callback = function(result, err)
      callback(result, err)
    end,
  })
end

local function get_current_branch(callback)
  local config = Config.get()
  if not config or not config.repo_path then
    callback("unknown", nil)
    return
  end
  M.execute_command("git rev-parse --abbrev-ref HEAD", {
    timeout_key = "status",
    operation_name = "Git branch check",
    callback = function(result, err)
      callback(result or "unknown", err)
    end,
  })
end

function M.get_ahead_behind_count(branch, callback)
  local config = Config.get()
  if not config or not config.repo_path or not config.main_branch then
    callback(0, 0, nil)
    return
  end

  local main = config.main_branch
  local compare_with = "origin/" .. main

  M.execute_command("git rev-list --left-right --count " .. branch .. "..." .. compare_with, {
    timeout_key = "status",
    operation_name = "Git count operation",
    callback = function(result, err)
      if not result then
        callback(0, 0, err)
        return
      end

      local ahead, behind = result:match("(%d+)%s+(%d+)")
      callback(tonumber(ahead) or 0, tonumber(behind) or 0, nil)
    end,
  })
end

local function is_commit_in_branch(commit_hash, branch, callback)
  local cmd = "git merge-base --is-ancestor "
    .. vim.fn.shellescape(commit_hash)
    .. " "
    .. vim.fn.shellescape(branch)
    .. " && echo yes || echo no"
  M.execute_command(cmd, {
    timeout_key = "status",
    operation_name = "Git branch check",
    callback = function(result, err)
      callback(result == "yes", err)
    end,
  })
end

function M.get_commit_log(current_branch, ahead_count, behind_count, callback)
  local config = Config.get()
  local main = config.main_branch
  local log_format = string.format("%s -n %d", LOG_FORMAT, config.log_count)
  local git_cmd
  local log_type

  if current_branch == main then
    if behind_count > 0 then
      git_cmd = string.format("git log %s origin/%s ^HEAD", log_format, main)
      log_type = "remote"
    else
      git_cmd = string.format("git log %s HEAD", log_format)
      log_type = "local"
    end
  else
    if ahead_count > 0 then
      git_cmd = string.format("git log %s %s ^%s", log_format, current_branch, main)
      log_type = "local"
    else
      git_cmd = string.format("git log %s %s ^%s", log_format, main, current_branch)
      log_type = "remote"
    end
  end

  M.execute_command(git_cmd, {
    timeout_key = "log",
    operation_name = "Git log operation",
    callback = function(result, err)
      if not result then
        callback({}, log_type, err)
        return
      end

      callback(parse_commits_from_output(result), log_type, nil)
    end,
  })
end

function M.get_remote_commits_not_in_local(current_branch, callback)
  local config = Config.get()
  local main = config.main_branch
  local compare_with = "origin/" .. main

  local git_cmd = string.format("git log -n %d %s %s ^%s", config.log_count, LOG_FORMAT, compare_with, current_branch)

  M.execute_command(git_cmd, {
    timeout_key = "log",
    operation_name = "Git log operation",
    callback = function(result, err)
      if not result then
        callback({}, err)
        return
      end

      callback(parse_commits_from_output(result), nil)
    end,
  })
end

-- Name the tracking ref explicitly instead of relying on the clone's fetch refspec: clones made
-- with `--single-branch` don't map main to origin/main, so a plain fetch never creates it.
local function main_branch_refspec(config)
  local main = config.main_branch
  return vim.fn.shellescape("+refs/heads/" .. main .. ":refs/remotes/origin/" .. main)
end

function M.get_repo_status(callback)
  local config = Config.get()
  -- Versioned mode only needs tags, so it must keep working when origin has no main_branch.
  local fetch_cmd = "git fetch --tags"
  if not config.versioned_releases_only then
    fetch_cmd = fetch_cmd .. " origin " .. main_branch_refspec(config)
  end
  -- --tags also fetches tags not reachable from fetched branches, so release checks that follow
  -- can list tags without a second network round-trip (see get_version_tags opts.fetch).
  M.execute_command(fetch_cmd, {
    timeout_key = "fetch",
    operation_name = "Git fetch operation",
    callback = function(_, fetch_err)
      if fetch_err then
        callback({ error = true })
        return
      end

      get_current_branch(function(branch, _)
        M.get_ahead_behind_count(branch, function(ahead, behind, count_err)
          -- A failed comparison yields 0/0, which would otherwise be reported as up to date
          if count_err and not config.versioned_releases_only then
            callback({ error = true })
            return
          end

          callback({
            branch = branch,
            ahead = ahead,
            behind = behind,
            is_main = branch == config.main_branch,
            error = false,
            up_to_date = behind == 0,
            has_local_changes = ahead > 0,
          })
        end)
      end)
    end,
  })
end

local function has_uncommitted_changes_simple(callback)
  M.execute_command("git status --porcelain", {
    timeout_key = "status",
    operation_name = "Git status",
    callback = function(result, err)
      if err then
        callback(nil, err)
      else
        -- If output is non-empty, there are uncommitted changes
        local has_changes = result and #vim.trim(result) > 0
        callback(has_changes, nil)
      end
    end,
  })
end

function M.rollback_to_commit(commit_hash, callback)
  local rollback_cmd = "git merge --abort 2>/dev/null || true; git rebase --abort 2>/dev/null || true; git reset --hard "
    .. commit_hash
  M.execute_command(rollback_cmd, {
    operation_name = "Rollback",
    callback = function(_, err)
      if err then
        callback(false, "Failed to rollback: " .. err)
      else
        callback(true, nil)
      end
    end,
  })
end

function M.are_commits_in_branch(commits, branch, callback)
  local result = {}
  local remaining = #commits

  if remaining == 0 then
    callback(result)
    return
  end

  for _, commit in ipairs(commits) do
    is_commit_in_branch(commit.hash, branch, function(is_in_branch, _)
      result[commit.hash] = is_in_branch
      remaining = remaining - 1
      if remaining == 0 then
        callback(result)
      end
    end)
  end
end

local function fetch_updates_async(callback)
  local config = Config.get()
  local repo_path = config.repo_path
  local cd_cmd = "cd " .. vim.fn.shellescape(repo_path) .. " && "

  execute_command_async(cd_cmd .. "git fetch origin " .. main_branch_refspec(config), "fetch", function(_, fetch_err)
    if fetch_err then
      local error_msg
      if fetch_err:match("timed out") then
        error_msg = "Git fetch operation timed out"
        vim.notify(error_msg, vim.log.levels.ERROR, { title = config.notify.timeout.title })
      else
        error_msg = "Failed to fetch updates: " .. (fetch_err or "Unknown error")
        vim.notify(error_msg, vim.log.levels.ERROR, { title = config.notify.error.title })
      end
      callback(false, error_msg)
      return
    end

    callback(true, nil)
  end)
end

M.STASH_MESSAGE = "updater-auto-stash"

-- Stash local changes, including untracked files.
-- Calls back with (stashed, err). `stashed` is true only if a new stash entry was actually
-- created: `git stash push` exits 0 with "No local changes to save" when there is nothing it
-- can stash, and popping in that case would apply an unrelated, older stash entry.
local function stash_local_changes(callback)
  local cmd = "before=$(git rev-parse -q --verify refs/stash || true); "
    .. "git stash push --include-untracked -m "
    .. vim.fn.shellescape(M.STASH_MESSAGE)
    .. " 2>&1 >/dev/null || exit 1; "
    .. "after=$(git rev-parse -q --verify refs/stash || true); "
    .. 'if [ "$before" != "$after" ]; then echo stashed; else echo nothing; fi'
  M.execute_command(cmd, {
    timeout_key = "status",
    operation_name = "Git stash",
    callback = function(result, err)
      if err then
        callback(false, err)
        return
      end
      callback(result == "stashed", nil)
    end,
  })
end

-- Re-apply the stash created by stash_local_changes (no-op if nothing was stashed).
-- On failure the stash entry is kept by git, and the user is told how to recover it.
local function restore_stash(stashed, callback)
  if not stashed then
    callback(true, nil)
    return
  end
  local config = Config.get()
  M.execute_command("git stash pop", {
    operation_name = "Git stash pop",
    callback = function(_, err)
      if err then
        vim.notify(
          "Could not re-apply your local changes automatically. They are saved in the stash as '"
            .. M.STASH_MESSAGE
            .. "'; run `git stash list` and `git stash pop` to recover them.\n"
            .. err,
          vim.log.levels.WARN,
          { title = config.notify.error.title }
        )
      end
      callback(err == nil, err)
    end,
  })
end

-- Execute update command (pull or merge). Local changes are stashed beforehand by the caller,
-- so this always runs on a clean working tree and a rollback cannot discard user changes.
local function execute_update_command(current_branch, callback)
  local config = Config.get()
  local repo_path = config.repo_path
  local cd_cmd = "cd " .. vim.fn.shellescape(repo_path) .. " && "
  local cmd, timeout_key

  if current_branch == config.main_branch then
    local flags_str = (config.git and config.git.rebase) and " --rebase" or ""
    cmd = "git pull" .. flags_str .. " origin " .. config.main_branch
    timeout_key = "pull"
  else
    cmd = "git merge origin/" .. config.main_branch .. " --no-edit"
    timeout_key = "merge"
  end

  execute_command_async(cd_cmd .. cmd, timeout_key, function(result, err)
    callback(result, err, timeout_key)
  end)
end

-- Handle update result and notify user.
-- Success is determined by the command's exit status: git pull/merge exit non-zero on conflicts
-- and failures. (Matching words like "error:" in successful output caused false rollbacks.)
-- Returns: success, message
local function handle_update_result(current_branch, result, err, timeout_key)
  local config = Config.get()
  if err then
    local error_msg
    if err:match("timed out") then
      error_msg = "Git " .. timeout_key .. " operation timed out"
      vim.notify(error_msg, vim.log.levels.ERROR, { title = config.notify.timeout.title })
    elseif err:match("CONFLICT") then
      error_msg = "Merge conflict detected. Your branch has been restored to its previous state."
      vim.notify(error_msg, vim.log.levels.ERROR, { title = config.notify.error.title })
    else
      error_msg = "Failed to update: " .. err
      vim.notify(error_msg, vim.log.levels.ERROR, { title = config.notify.error.title })
    end
    return false, error_msg
  end

  local success_msg
  if (result or ""):match("Already up to date") then
    success_msg = "Already up to date with origin/" .. config.main_branch
  elseif current_branch == config.main_branch then
    success_msg = "Successfully pulled changes from origin/" .. config.main_branch
  else
    success_msg = "Successfully merged origin/" .. config.main_branch .. " into " .. current_branch
  end
  vim.notify(success_msg, vim.log.levels.INFO, { title = config.notify.updated.title })
  return true, success_msg
end

-- Update repo (fetch + pull/merge with rollback on failure)
function M.update_repo(callback)
  local config = Config.get()
  -- Get current branch first
  get_current_branch(function(current_branch, branch_err)
    if branch_err or not current_branch or current_branch == "unknown" then
      callback(false, "Failed to get current branch: " .. (branch_err or "Unknown error"))
      return
    end

    -- Step 1: Save current HEAD for potential rollback
    M.get_current_commit(function(saved_head, head_err)
      if head_err or not saved_head then
        callback(false, "Failed to save current state: " .. (head_err or "Unknown error"))
        return
      end

      -- Step 2: Check for uncommitted changes
      has_uncommitted_changes_simple(function(has_uncommitted, status_err)
        if status_err then
          callback(false, "Failed to check working directory status: " .. status_err)
          return
        end

        -- With autostash disabled, refuse rather than risk a rollback over local changes
        local autostash = not (config.git and config.git.autostash == false)
        if has_uncommitted and current_branch == config.main_branch and not autostash then
          callback(false, "Uncommitted changes exist. Commit or stash them, or enable git.autostash.")
          return
        end

        -- Step 3: Fetch updates
        fetch_updates_async(function(fetch_success, fetch_error)
          if not fetch_success then
            callback(false, fetch_error)
            return
          end

          -- Step 4: Stash local changes so the update and any rollback run on a clean tree
          local function with_stash(fn)
            if not has_uncommitted then
              fn(false)
              return
            end
            stash_local_changes(function(stashed, stash_err)
              if stash_err then
                callback(false, "Failed to stash local changes: " .. stash_err)
                return
              end
              fn(stashed)
            end)
          end

          with_stash(function(stashed)
            -- Step 5: Execute update command
            execute_update_command(current_branch, function(result, err, timeout_key)
              local success, message = handle_update_result(current_branch, result, err, timeout_key)

              if success then
                -- Step 6a: Re-apply local changes on top of the update
                restore_stash(stashed, function()
                  callback(true, message)
                end)
                return
              end

              -- Step 6b: Roll back, then re-apply local changes onto the restored state
              M.rollback_to_commit(saved_head, function(rollback_success, rollback_err)
                if not rollback_success then
                  local full_error = message .. " Rollback also failed: " .. (rollback_err or "Unknown error")
                  if stashed then
                    full_error = full_error
                      .. " Your local changes are saved in the stash as '"
                      .. M.STASH_MESSAGE
                      .. "'."
                  end
                  vim.notify(full_error, vim.log.levels.ERROR, { title = config.notify.error.title })
                  callback(false, full_error)
                  return
                end

                restore_stash(stashed, function()
                  vim.notify(
                    "Operation failed but your branch has been restored to its previous state.",
                    vim.log.levels.WARN,
                    { title = config.notify.error.title }
                  )
                  callback(false, message)
                end)
              end)
            end)
          end)
        end)
      end)
    end)
  end)
end

function M.validate_git_repository(callback)
  local config = Config.get()
  local path = config and config.repo_path
  if not path then
    callback(false, "No repository path provided")
    return
  end

  if validation_cache[path] ~= nil then
    callback(validation_cache[path], validation_cache[path] == false and "Cached: invalid git repository" or nil)
    return
  end

  -- Quick check: does .git exist?
  local git_dir = path .. "/.git"
  if vim.fn.isdirectory(git_dir) == 0 and vim.fn.filereadable(git_dir) == 0 then
    validation_cache[path] = false
    callback(false, "Directory is not a git repository (no .git found): " .. path)
    return
  end

  -- Full validation async
  local test_cmd = "cd " .. vim.fn.shellescape(path) .. " && git rev-parse --is-inside-work-tree"
  vim.system({ "bash", "-c", test_cmd }, { text = true, timeout = 5000 }, function(obj)
    vim.schedule(function()
      if obj.code ~= 0 or not obj.stdout or vim.trim(obj.stdout) ~= "true" then
        validation_cache[path] = false
        callback(false, "Directory is not a valid git repository: " .. path)
      else
        validation_cache[path] = true
        callback(true, nil)
      end
    end)
  end)
end

-- Clear validation cache (useful for testing or after repo changes)
function M.clear_validation_cache()
  validation_cache = {}
end

-- Get validation status for a path (returns: nil if not checked, true if valid, false if invalid)
function M.get_validation_status(path)
  return validation_cache[path]
end

-- Get list of version tags sorted by commit timestamp (newest first)
-- opts.fetch (default true): run `git fetch --tags` first. Pass false when tags were just fetched.
function M.get_version_tags(callback, opts)
  local config = Config.get()
  local pattern = config.version_tag_pattern or "v*"
  local fetch = not (opts and opts.fetch == false)
  -- Fetch tags first, then list them sorted by the commit date they point to.
  -- The last --sort key is primary; -v:refname breaks ties for tags created in the same second
  -- (otherwise git falls back to ascending name order and an older tag can look "latest").
  M.execute_command(
    (fetch and "git fetch --tags --quiet && " or "")
      .. "git tag -l "
      .. vim.fn.shellescape(pattern)
      .. " --sort=-v:refname --sort=-creatordate",
    {
      timeout_key = "status",
      operation_name = "Git tag list",
      callback = function(result, err)
        if err then
          callback({}, err)
          return
        end

        local tags = {}
        if result then
          for line in result:gmatch("[^\r\n]+") do
            local tag = vim.trim(line)
            if tag ~= "" then
              table.insert(tags, tag)
            end
          end
        end
        callback(tags, nil)
      end,
    }
  )
end

-- Check if HEAD is on a tag, returns tag name or nil
function M.get_head_tag(callback)
  M.execute_command("git describe --tags --exact-match HEAD 2>/dev/null || echo ''", {
    timeout_key = "status",
    operation_name = "Git tag check",
    callback = function(result, err)
      if err then
        callback(nil, err)
        return
      end

      local tag = result and vim.trim(result) or ""
      if tag == "" then
        callback(nil, nil)
      else
        callback(tag, nil)
      end
    end,
  })
end

-- Checkout a specific tag (creates detached HEAD)
function M.checkout_tag(tag_name, callback)
  -- First, discard any lockfile changes that might block checkout
  -- Then checkout the tag in a single command chain
  local discard_lockfiles = "git checkout -- lazy-lock.json mason-lock.json 2>/dev/null || true"
  local checkout_tag = "git checkout " .. vim.fn.shellescape(tag_name)
  local combined_cmd = discard_lockfiles .. " && " .. checkout_tag

  M.execute_command(combined_cmd, {
    operation_name = "Git checkout tag",
    callback = function(_result, err)
      if err then
        callback(false, "Failed to checkout tag: " .. (err or "unknown error"))
      else
        callback(true, nil)
      end
    end,
  })
end

-- Expose uncommitted changes check (already exists as local, make it public)
-- Check if a file path is a lockfile that can be auto-discarded
local function is_lockfile(filepath)
  return filepath:match("lazy%-lock%.json$") or filepath:match("mason%-lock%.json$")
end

-- Parse git status porcelain output into list of changed files
local function parse_status_files(status_output)
  local files = {}
  if not status_output or status_output == "" then
    return files
  end

  for line in status_output:gmatch("[^\r\n]+") do
    -- Porcelain format: XY filename (where XY is 2-char status)
    local filepath = line:match("^.. (.+)$")
    if filepath then
      -- Handle renamed files (old -> new format)
      local renamed = filepath:match("^.+ %-> (.+)$")
      if renamed then
        filepath = renamed
      end
      table.insert(files, filepath)
    end
  end
  return files
end

function M.has_uncommitted_changes(callback)
  M.execute_command("git status --porcelain", {
    timeout_key = "status",
    operation_name = "Git status",
    -- Porcelain lines start with a two-char status that may begin with a space (" M file"),
    -- so the output must not be trimmed or the first entry becomes unparseable.
    trim = false,
    callback = function(result, err)
      if err then
        callback(nil, err)
        return
      end

      if not result or vim.trim(result) == "" then
        -- No changes at all
        callback(false, nil)
        return
      end

      -- Parse the changed files
      local changed_files = parse_status_files(result)

      if #changed_files == 0 then
        -- Output was non-empty but nothing parsed; be conservative and block
        callback(true, nil)
        return
      end

      -- Check if ALL changed files are lockfiles
      local non_lockfile_changes = {}
      local lockfile_changes = {}

      for _, filepath in ipairs(changed_files) do
        if is_lockfile(filepath) then
          table.insert(lockfile_changes, filepath)
        else
          table.insert(non_lockfile_changes, filepath)
        end
      end

      if #non_lockfile_changes > 0 then
        -- There are non-lockfile changes, block the update
        callback(true, nil)
        return
      end

      -- Only lockfile changes - discard them and proceed
      local checkout_cmd = "git checkout --"
      for _, filepath in ipairs(lockfile_changes) do
        checkout_cmd = checkout_cmd .. " " .. vim.fn.shellescape(filepath)
      end

      M.execute_command(checkout_cmd, {
        timeout_key = "checkout",
        operation_name = "Discard lockfile changes",
        callback = function(_, checkout_err)
          -- If discarding failed, treat as having changes
          callback(checkout_err ~= nil, nil)
        end,
      })
    end,
  })
end

-- Get the latest release tag that is an ancestor of the given ref (or HEAD)
-- This finds the most recent version tag reachable from the current commit
function M.get_latest_release_for_ref(ref, callback)
  local config = Config.get()
  ref = ref or "HEAD"
  local pattern = config.version_tag_pattern or "v*"
  M.execute_command(
    "git describe --tags --abbrev=0 --match " .. vim.fn.shellescape(pattern) .. " " .. ref .. " 2>/dev/null || echo ''",
    {
      timeout_key = "status",
      operation_name = "Git release check",
      callback = function(result, err)
        if err then
          callback(nil, err)
          return
        end

        local tag = result and vim.trim(result) or ""
        if tag == "" then
          callback(nil, nil)
        else
          callback(tag, nil)
        end
      end,
    }
  )
end

-- Count commits between a tag and HEAD (commits since release)
function M.get_commits_since_tag(tag, callback)
  if not tag then
    callback(0, nil)
    return
  end

  M.execute_command("git rev-list " .. vim.fn.shellescape(tag) .. "..HEAD --count", {
    timeout_key = "status",
    operation_name = "Git commit count",
    callback = function(result, err)
      if err then
        callback(0, err)
        return
      end

      local count = tonumber(vim.trim(result or "0")) or 0
      callback(count, nil)
    end,
  })
end

-- Natural comparison of prerelease identifiers: digit runs compare numerically, so
-- "rc10" > "rc9" and "beta.11" > "beta.2". Returns 1, -1 or 0.
local function compare_prerelease(a, b)
  local function chunks(str)
    local out = {}
    for digits, text in str:gmatch("(%d*)(%D*)") do
      if digits ~= "" then
        table.insert(out, tonumber(digits))
      end
      if text ~= "" then
        table.insert(out, text)
      end
    end
    return out
  end
  local ca, cb = chunks(a), chunks(b)
  for i = 1, math.max(#ca, #cb) do
    local x, y = ca[i], cb[i]
    if x == nil then
      return -1
    elseif y == nil then
      return 1
    elseif type(x) ~= type(y) then
      -- Numeric identifiers sort before alphanumeric ones (as in semver)
      return type(x) == "number" and -1 or 1
    elseif x ~= y then
      return x > y and 1 or -1
    end
  end
  return 0
end

-- Compare two version tags to see if remote is newer
-- Returns: 1 if tag1 > tag2, -1 if tag1 < tag2, 0 if equal
function M.compare_version_tags(tag1, tag2)
  if not tag1 and not tag2 then
    return 0
  end
  if not tag1 then
    return -1
  end
  if not tag2 then
    return 1
  end

  -- Extract version numbers from tags like "v1.2.3" or "v1.2.3-pre"
  local function parse_version(tag)
    -- Match version with optional prerelease suffix
    local major, minor, patch, prerelease = tag:match("v?(%d+)%.?(%d*)%.?(%d*)%-?(.*)")
    return {
      tonumber(major) or 0,
      tonumber(minor) or 0,
      tonumber(patch) or 0,
      prerelease or "",
    }
  end

  local v1 = parse_version(tag1)
  local v2 = parse_version(tag2)

  -- Compare major, minor, patch
  for i = 1, 3 do
    if v1[i] > v2[i] then
      return 1
    elseif v1[i] < v2[i] then
      return -1
    end
  end

  -- If versions are equal, compare prerelease (no prerelease > prerelease)
  -- e.g., v1.0.0 > v1.0.0-pre, v1.0.0-pre2 > v1.0.0-pre1
  local pre1 = v1[4]
  local pre2 = v2[4]

  if pre1 == "" and pre2 ~= "" then
    return 1 -- No prerelease > prerelease
  elseif pre1 ~= "" and pre2 == "" then
    return -1 -- Prerelease < no prerelease
  elseif pre1 ~= pre2 then
    return compare_prerelease(pre1, pre2)
  end

  return 0
end

-- Get the list of commits since a tag (for display)
function M.get_commits_since_tag_list(tag, callback)
  if not tag then
    callback({}, nil)
    return
  end

  M.execute_command("git log " .. LOG_FORMAT .. " " .. vim.fn.shellescape(tag) .. "..HEAD", {
    timeout_key = "log",
    operation_name = "Git commits since tag",
    callback = function(result, err)
      if err then
        callback({}, err)
        return
      end

      local commits = {}
      if result then
        for line in result:gmatch("[^\r\n]+") do
          local parts = vim.split(line, FIELD_SEP, { plain = true })
          if #parts >= 4 then
            table.insert(commits, {
              hash = vim.trim(parts[1] or ""),
              message = vim.trim(parts[2] or ""),
              author = vim.trim(parts[3] or ""),
              date = vim.trim(parts[4] or ""),
            })
          end
        end
      end
      callback(commits, nil)
    end,
  })
end

-- Get the commit info for a specific tag
function M.get_tag_commit_info(tag, callback)
  if not tag then
    callback(nil, nil)
    return
  end

  M.execute_command("git log " .. LOG_FORMAT .. " -1 " .. vim.fn.shellescape(tag), {
    timeout_key = "log",
    operation_name = "Git tag commit",
    callback = function(result, err)
      if err then
        callback(nil, err)
        return
      end

      if result then
        local parts = vim.split(result, FIELD_SEP, { plain = true })
        if #parts >= 4 then
          callback({
            hash = vim.trim(parts[1] or ""),
            message = vim.trim(parts[2] or ""),
            author = vim.trim(parts[3] or ""),
            date = vim.trim(parts[4] or ""),
            tag = tag,
          }, nil)
          return
        end
      end
      callback(nil, nil)
    end,
  })
end

-- Get releases (tags) between current tag and latest tag
-- Returns tags newer than current_tag, sorted newest first
function M.get_releases_since_tag(current_tag, all_tags, callback)
  if not current_tag or not all_tags or #all_tags == 0 then
    callback({}, nil)
    return
  end

  -- all_tags is sorted newest first, so we collect tags until we hit current_tag
  local releases_since = {}
  for _, tag in ipairs(all_tags) do
    if tag == current_tag then
      break
    end
    table.insert(releases_since, tag)
  end

  -- Get commit info for each release
  local results = {}
  local remaining = #releases_since

  if remaining == 0 then
    callback({}, nil)
    return
  end

  for i, tag in ipairs(releases_since) do
    M.get_tag_commit_info(tag, function(commit_info, _)
      results[i] = commit_info or { tag = tag, hash = "", message = "", author = "", date = "" }
      remaining = remaining - 1
      if remaining == 0 then
        -- Filter out nil entries and return in order
        local final = {}
        for j = 1, #releases_since do
          if results[j] then
            table.insert(final, results[j])
          end
        end
        callback(final, nil)
      end
    end)
  end
end

-- Get releases before (older than) a given tag
-- Returns tags sorted newest first (closest to current first)
function M.get_releases_before_tag(current_tag, all_tags, max_count, callback)
  if not current_tag or not all_tags or #all_tags == 0 then
    callback({}, nil)
    return
  end

  -- all_tags is sorted newest first, so we collect tags after we hit current_tag
  local releases_before = {}
  local found_current = false
  for _, tag in ipairs(all_tags) do
    if found_current then
      table.insert(releases_before, tag)
      if max_count and #releases_before >= max_count then
        break
      end
    elseif tag == current_tag then
      found_current = true
    end
  end

  -- Get commit info for each release
  local results = {}
  local remaining = #releases_before

  if remaining == 0 then
    callback({}, nil)
    return
  end

  for i, tag in ipairs(releases_before) do
    M.get_tag_commit_info(tag, function(commit_info, _)
      results[i] = commit_info or { tag = tag, hash = "", message = "", author = "", date = "" }
      remaining = remaining - 1
      if remaining == 0 then
        -- Filter out nil entries and return in order
        local final = {}
        for j = 1, #releases_before do
          if results[j] then
            table.insert(final, results[j])
          end
        end
        callback(final, nil)
      end
    end)
  end
end

-- Check if we're on a detached HEAD
function M.is_detached_head(callback)
  M.execute_command("git symbolic-ref -q HEAD >/dev/null 2>&1 && echo 'attached' || echo 'detached'", {
    timeout_key = "status",
    operation_name = "Git HEAD check",
    callback = function(result, err)
      if err then
        callback(false, err)
        return
      end
      callback(vim.trim(result or "") == "detached", nil)
    end,
  })
end

-- Get release details for a tag
function M.get_release_details(tag, prev_tag, callback)
  if not tag then
    callback(nil, "No tag provided")
    return
  end

  -- Get Status for remote_url
  local Status = require("updater.status")

  -- Build release URL from remote_url if available
  local release_url = nil
  if Status.state.remote_url then
    release_url = Status.state.remote_url .. "/releases/tag/" .. tag
  end

  local details = {
    tag = tag,
    commit = nil,
    date = nil,
    url = release_url,
    title = nil,
    description = nil,
    lines_added = 0,
    lines_deleted = 0,
    lines_changed = 0,
    plugin_changes = 0,
    mason_changes = 0,
  }

  local pending = 5 -- Number of async operations
  local function check_done()
    pending = pending - 1
    if pending == 0 then
      callback(details, nil)
    end
  end

  -- 1. Get tag commit hash
  M.execute_command("git rev-list -n 1 " .. vim.fn.shellescape(tag), {
    timeout_key = "log",
    operation_name = "Git tag commit",
    callback = function(result, _)
      if result then
        details.commit = vim.trim(result):sub(1, 7) -- Short hash
      end
      check_done()
    end,
  })

  -- 2. Get tag date
  M.execute_command("git log -1 --format=%ai " .. vim.fn.shellescape(tag), {
    timeout_key = "log",
    operation_name = "Git tag date",
    callback = function(result, _)
      if result then
        details.date = vim.trim(result):sub(1, 10) -- Just the date part YYYY-MM-DD
      end
      check_done()
    end,
  })

  -- 3. Get tag message (title and description)
  M.execute_command("git tag -l --format='%(contents:subject)%1f%(contents:body)' " .. vim.fn.shellescape(tag), {
    timeout_key = "tag",
    operation_name = "Git tag message",
    callback = function(result, _)
      if result then
        local parts = vim.split(result, FIELD_SEP, { plain = true })
        details.title = vim.trim(parts[1] or "")
        details.description = vim.trim(parts[2] or "")
        -- Clean up empty values
        if details.title == "" then
          details.title = nil
        end
        if details.description == "" then
          details.description = nil
        end
      end
      check_done()
    end,
  })

  -- 4. Get diff stats
  -- If prev_tag exists, compare between tags; otherwise show stats for the tag's commit
  local diff_cmd
  if prev_tag then
    diff_cmd = "git diff --shortstat " .. vim.fn.shellescape(prev_tag) .. ".." .. vim.fn.shellescape(tag)
  else
    -- For the first tag, show the commit's own stats
    diff_cmd = "git show --shortstat --format='' " .. vim.fn.shellescape(tag)
  end

  M.execute_command(diff_cmd, {
    timeout_key = "diff",
    operation_name = "Git diff stats",
    callback = function(result, _)
      if result then
        -- Parse "X files changed, Y insertions(+), Z deletions(-)"
        local added = result:match("(%d+) insertion")
        local deleted = result:match("(%d+) deletion")
        local changed = result:match("(%d+) file")
        details.lines_added = tonumber(added) or 0
        details.lines_deleted = tonumber(deleted) or 0
        details.lines_changed = tonumber(changed) or 0
      end
      check_done()
    end,
  })

  -- 5. Get plugin and mason lock changes
  -- If prev_tag exists, compare between tags; otherwise show stats for the tag's commit
  local numstat_cmd
  if prev_tag then
    numstat_cmd = "git diff --numstat " .. vim.fn.shellescape(prev_tag) .. ".." .. vim.fn.shellescape(tag)
  else
    -- For the first tag, show the commit's own file stats
    numstat_cmd = "git show --numstat --format='' " .. vim.fn.shellescape(tag)
  end

  M.execute_command(numstat_cmd, {
    timeout_key = "diff",
    operation_name = "Git lockfile changes",
    callback = function(result, _)
      if result then
        for line in result:gmatch("[^\n]+") do
          local added, deleted, file = line:match("(%d+)%s+(%d+)%s+(.+)")
          if file then
            local changes = (tonumber(added) or 0) + (tonumber(deleted) or 0)
            -- Check if this is a lazy lockfile (could be at any path)
            if file:match("lazy%-lock%.json$") then
              -- Each plugin change typically has 2 lines (old and new commit)
              details.plugin_changes = math.floor(changes / 2)
            -- Check if this is a mason lockfile
            elseif file:match("mason%-lock%.json$") then
              details.mason_changes = math.floor(changes / 2)
            end
          end
        end
      end
      check_done()
    end,
  })

  -- Construct GitHub URL
  pending = pending + 1
  M.get_remote_url(function(remote_url, _)
    if remote_url then
      -- Convert git URL to HTTPS URL for releases
      local https_url = remote_url:gsub("git@github%.com:", "https://github.com/"):gsub("%.git$", "")
      details.url = https_url .. "/releases/tag/" .. tag
    end
    check_done()
  end)
end

-- Get remote URL for the repo
function M.get_remote_url(callback)
  M.execute_command("git remote get-url origin", {
    timeout_key = "remote",
    operation_name = "Git remote URL",
    callback = function(result, err)
      if err then
        callback(nil, err)
        return
      end
      callback(vim.trim(result or ""), nil)
    end,
  })
end

return M
