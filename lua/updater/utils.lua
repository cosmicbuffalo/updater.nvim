local Config = require("updater.config")
local M = {}

function M.create_render_callback()
  return function(mode)
    local config = Config.get()
    local Window = require("updater.window")
    if mode == "loading" then
      Window.render_loading_state(config)
    else
      Window.render(config)
    end
  end
end

function M.generate_outdated_message(config, status)
  if status.ahead > 0 then
    return "Your branch is ahead by "
      .. status.ahead
      .. " commit(s) and behind by "
      .. status.behind
      .. " commit(s). Press "
      .. config.keymap.open
      .. " to open the updater."
  else
    return config.notify.outdated.message
  end
end

-- Messages for versioned_releases_only mode, based on release state rather than commit counts
function M.generate_release_outdated_message(config, state)
  local latest = state.latest_remote_release or "unknown"
  local current = state.current_release or "none"
  return "New release "
    .. latest
    .. " available (current: "
    .. current
    .. "). Press "
    .. config.keymap.open
    .. " to open the updater."
end

function M.generate_up_to_date_message(config, status)
  if status.ahead > 0 then
    return "Your branch is up to date! (but ahead by " .. status.ahead .. " commits)."
  else
    return config.notify.up_to_date.message
  end
end

return M
