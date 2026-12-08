local M = {}

local health = vim.health

-- Check if gh CLI is available and authenticated
local function check_gh_auth()
  if vim.fn.executable("gh") ~= 1 then
    return false, "not installed"
  end

  -- Check if gh is authenticated (synchronous check for health)
  local result = vim.fn.system("gh auth status 2>&1")
  if vim.v.shell_error ~= 0 then
    if result:match("not logged in") or result:match("not logged into") then
      return false, "not authenticated"
    end
    return false, "auth check failed"
  end

  return true, "authenticated"
end

-- Cache for API method detection
local api_method_cache = {
  method = nil, -- "gh" | "curl" | "none" | nil (nil = not checked yet)
  checked_at = 0,
  ttl = 300, -- 5 minutes
  pending = nil, -- list of callbacks waiting on an in-flight detection
}

local function cache_is_fresh()
  return api_method_cache.method ~= nil and (os.time() - api_method_cache.checked_at) < api_method_cache.ttl
end

local function from_sentinel(method)
  if method == "none" then
    return nil
  end
  return method
end

-- Detect the best available GitHub API method without blocking the editor.
-- `gh auth status` can make a network round-trip, so it runs via vim.system.
-- callback(method) where method is "gh" | "curl" | nil
function M.detect_github_api_method(callback)
  if cache_is_fresh() then
    callback(from_sentinel(api_method_cache.method))
    return
  end

  -- Coalesce concurrent detections into one gh invocation
  if api_method_cache.pending then
    table.insert(api_method_cache.pending, callback)
    return
  end
  api_method_cache.pending = { callback }

  local function finish(method)
    api_method_cache.method = method
    api_method_cache.checked_at = os.time()
    local waiters = api_method_cache.pending or {}
    api_method_cache.pending = nil
    for _, cb in ipairs(waiters) do
      cb(from_sentinel(method))
    end
  end

  local function fallback()
    finish(vim.fn.executable("curl") == 1 and "curl" or "none")
  end

  if vim.fn.executable("gh") ~= 1 then
    fallback()
    return
  end

  vim.system({ "gh", "auth", "status" }, { text = true, timeout = 10000 }, function(obj)
    vim.schedule(function()
      if obj.code == 0 then
        finish("gh")
      else
        fallback()
      end
    end)
  end)
end

-- Non-blocking accessor for the GitHub API method.
-- Returns (method, known): the last detected method ("gh" | "curl" | nil) and whether detection
-- has completed at least once. Kicks off a background (re)detection when the cache is stale.
function M.get_github_api_method()
  if not cache_is_fresh() then
    M.detect_github_api_method(function() end)
  end
  return from_sentinel(api_method_cache.method), api_method_cache.method ~= nil
end

-- Clear the API method cache (useful after auth changes)
function M.clear_api_cache()
  api_method_cache.method = nil
  api_method_cache.checked_at = 0
end

function M.check()
  health.start("updater.nvim")

  if vim.fn.executable("git") == 1 then
    health.ok("git command available")
  else
    health.error("git command not found in PATH", { "Install git and ensure it's in your PATH" })
  end

  -- Check GitHub API availability (for release metadata)
  local gh_ok, gh_status = check_gh_auth()
  if gh_ok then
    health.ok("gh CLI authenticated - GitHub release metadata enabled (private repos supported)")
  else
    if gh_status == "not installed" then
      if vim.fn.executable("curl") == 1 then
        health.warn("gh CLI not installed - using curl for GitHub API (public repos only)", {
          "Install gh CLI for private repository support: https://cli.github.com/",
          "Release titles and notes from GitHub will only work for public repos",
        })
      else
        health.warn("gh CLI not installed and curl not available", {
          "Install gh CLI for GitHub release metadata: https://cli.github.com/",
          "Or install curl for public repo support",
          "Plugin will use git tag data only (no GitHub release titles/notes)",
        })
      end
    elseif gh_status == "not authenticated" then
      if vim.fn.executable("curl") == 1 then
        health.warn("gh CLI not authenticated - using curl for GitHub API (public repos only)", {
          "Run 'gh auth login' for private repository support",
          "Release titles and notes from GitHub will only work for public repos",
        })
      else
        health.warn("gh CLI not authenticated and curl not available", {
          "Run 'gh auth login' for GitHub release metadata",
          "Or install curl for public repo support",
          "Plugin will use git tag data only (no GitHub release titles/notes)",
        })
      end
    else
      health.warn("gh CLI auth check failed: " .. gh_status, {
        "Try running 'gh auth status' to diagnose",
      })
    end
  end

  local nvim_version = vim.version()
  if nvim_version.major > 0 or (nvim_version.major == 0 and nvim_version.minor >= 10) then
    health.ok("Neovim version " .. tostring(nvim_version) .. " (0.10+ required for async operations)")
  else
    health.error("Neovim version " .. tostring(nvim_version) .. " is too old", {
      "updater.nvim requires Neovim 0.10 or later for vim.system() support",
      "Please upgrade Neovim",
    })
  end

  local ok, _ = pcall(require, "updater")
  if not ok then
    health.error("Failed to load updater module")
    return
  end

  local status_ok, Status = pcall(require, "updater.status")
  if not status_ok then
    health.error("Failed to load updater.status module")
    return
  end

  local plugins_ok, Plugins = pcall(require, "updater.plugins")
  if plugins_ok and Plugins.is_lazy_available() then
    health.ok("lazy.nvim detected - plugin update tracking enabled")
  else
    health.info("lazy.nvim not detected - plugin update tracking disabled")
  end

  local progress_ok, Progress = pcall(require, "updater.progress")
  if progress_ok and Progress.is_fidget_available() then
    health.ok("fidget.nvim detected - progress indicators enabled")
  else
    health.info("fidget.nvim not detected - using notifications only")
  end

  if Status.state.debug_enabled then
    health.warn("Debug mode is enabled", {
      "Debug mode simulates updates and may not reflect real repository state",
      "Run :UpdaterDebugToggle to disable",
    })
  else
    health.ok("Debug mode disabled")
  end
end

return M
